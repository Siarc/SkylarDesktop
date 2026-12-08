//! Attachments (FORMATS sections 5 and 9, D15, F5-D6): files encrypted under
//! a random 32-byte file key, in 64 KiB chunks, so large files stream in
//! both directions and every chunk is authenticated on its own.
//!
//! ```text
//! file      = AttachmentHeader ‖ chunk 0 ‖ … ‖ chunk (count − 1)
//! header    = blob(0x0C, 1: BE32(65536), 2: BE32(count), 3: BE64(size))   (24 bytes)
//! count     = max(1, ⌈size / 65536⌉)        (an empty file is one empty last chunk)
//! schedule  = HKDF(Z32, file key, "Skylar_Attachment_v2", 39)   (label, not a secret; gitleaks:allow)
//!             → chunk key [0:32], nonce prefix [32:39]
//! nonce(i)  = prefix ‖ BE32(i) ‖ (0x01 for the last chunk, else 0x00)
//! chunk i   = AES-256-GCM(chunk key, nonce(i), AD = "SkylarAttachment2" ‖ header, plaintext i) ‖ tag
//! ```
//!
//! Every chunk but the last holds 65536 plaintext bytes (65552 encrypted).
//! The header is bound into every chunk, the index and the last flag into
//! every nonce, so a cut, reordered, spliced or re-headed file fails. The
//! file key travels inside the encrypted message, never next to the file.
//!
//! The file's exact size is visible to the server (the spec does not pad
//! attachments).
//!
//! Streaming: [`encrypt_stream`] and [`decrypt_stream`] hold one chunk in
//! memory. [`decrypt_stream`] writes authenticated chunks as it goes, but a
//! truncated or extended file, or a digest mismatch, is only detected at the
//! end: write to a temporary file and keep it only on success.

use std::io::{ErrorKind, Read, Write};

use sha2::{Digest, Sha256};
use zeroize::Zeroizing;

use crate::error::{Error, Result};
use crate::primitives::{aes256gcm_open, aes256gcm_seal, hkdf_sha256, TAG_SIZE};
use crate::rng::Random;
use crate::v2::encoding::{decode, encode, BlobType, Fields};

/// Plaintext bytes per chunk (all but the last).
pub const CHUNK_SIZE: usize = 65_536;
/// Size of the encoded [`Header`].
pub const HEADER_SIZE: usize = 24;
/// Size of a file key.
pub const KEY_SIZE: usize = 32;
/// Size of the digest (SHA-256 of the encrypted file).
pub const DIGEST_SIZE: usize = 32;

const LABEL: &[u8] = b"Skylar_Attachment_v2";
const AD_PREFIX: &[u8] = b"SkylarAttachment2";

/// A file's random key. Wiped on drop.
pub struct FileKey(Zeroizing<[u8; KEY_SIZE]>);

impl FileKey {
    /// Draws a new key (32 bytes).
    pub fn generate(rng: &mut dyn Random) -> Result<Self> {
        let mut key = Zeroizing::new([0u8; KEY_SIZE]);
        rng.fill(key.as_mut())?;
        Ok(FileKey(key))
    }

    pub fn from_bytes(bytes: &[u8]) -> Result<Self> {
        let key: [u8; KEY_SIZE] = bytes.try_into().map_err(|_| Error::InvalidLength)?;
        Ok(FileKey(Zeroizing::new(key)))
    }

    pub fn as_bytes(&self) -> &[u8; KEY_SIZE] {
        &self.0
    }
}

/// The attachment header: plaintext size and chunk count (the chunk size is
/// always [`CHUNK_SIZE`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Header {
    pub size: u64,
    pub chunk_count: u32,
}

impl Header {
    /// The header for a file of `size` bytes.
    pub fn for_size(size: u64) -> Result<Self> {
        let count = size.div_ceil(CHUNK_SIZE as u64).max(1);
        let chunk_count = u32::try_from(count).map_err(|_| Error::InvalidLength)?;
        Ok(Header { size, chunk_count })
    }

    pub fn encode(&self) -> Result<Vec<u8>> {
        let mut f = Fields::new();
        f.set(1, (CHUNK_SIZE as u32).to_be_bytes().to_vec());
        f.set(2, self.chunk_count.to_be_bytes().to_vec());
        f.set(3, self.size.to_be_bytes().to_vec());
        encode(BlobType::AttachmentHeader, &f)
    }

    /// Decodes and checks a header: chunk size 65536 and a count that
    /// matches the size, else [`Error::Malformed`].
    pub fn decode(bytes: &[u8]) -> Result<Self> {
        let f = decode(bytes, BlobType::AttachmentHeader)?;
        let chunk = u32::from_be_bytes(f.req(1)?.try_into().map_err(|_| Error::Malformed)?);
        let count = u32::from_be_bytes(f.req(2)?.try_into().map_err(|_| Error::Malformed)?);
        let size = u64::from_be_bytes(f.req(3)?.try_into().map_err(|_| Error::Malformed)?);
        let header = Header::for_size(size).map_err(|_| Error::Malformed)?;
        if chunk as usize != CHUNK_SIZE || count != header.chunk_count {
            return Err(Error::Malformed);
        }
        Ok(header)
    }

    /// Plaintext bytes in chunk `index`.
    pub fn plain_len(&self, index: u32) -> usize {
        if index + 1 < self.chunk_count {
            CHUNK_SIZE
        } else {
            (self.size - (self.chunk_count as u64 - 1) * CHUNK_SIZE as u64) as usize
        }
    }

    /// Size of the whole encrypted file (header and chunks).
    pub fn encrypted_size(&self) -> u64 {
        HEADER_SIZE as u64 + self.size + self.chunk_count as u64 * TAG_SIZE as u64
    }
}

/// Size of the encrypted file for a plaintext of `size` bytes.
pub fn encrypted_size(size: u64) -> Result<u64> {
    Ok(Header::for_size(size)?.encrypted_size())
}

struct Schedule {
    key: Zeroizing<[u8; 32]>,
    prefix: [u8; 7],
    ad: Vec<u8>,
}

impl Schedule {
    fn new(key: &FileKey, header: &[u8]) -> Result<Self> {
        let mut okm = Zeroizing::new([0u8; 39]);
        hkdf_sha256(&[], key.as_bytes(), LABEL, okm.as_mut())?;
        let mut chunk_key = Zeroizing::new([0u8; 32]);
        chunk_key.copy_from_slice(&okm[..32]);
        let prefix: [u8; 7] = okm[32..39].try_into().expect("7 bytes");
        let mut ad = Vec::with_capacity(AD_PREFIX.len() + header.len());
        ad.extend_from_slice(AD_PREFIX);
        ad.extend_from_slice(header);
        Ok(Schedule { key: chunk_key, prefix, ad })
    }

    fn nonce(&self, index: u32, last: bool) -> [u8; 12] {
        let mut n = [0u8; 12];
        n[..7].copy_from_slice(&self.prefix);
        n[7..11].copy_from_slice(&index.to_be_bytes());
        n[11] = last as u8;
        n
    }
}

/// Encrypts a file chunk by chunk: write [`Encryptor::header`], then the
/// result of [`Encryptor::encrypt_chunk`] for each chunk in order.
pub struct Encryptor {
    schedule: Schedule,
    header: Header,
    header_bytes: Vec<u8>,
    next: u32,
}

impl Encryptor {
    pub fn new(key: &FileKey, size: u64) -> Result<Self> {
        let header = Header::for_size(size)?;
        let header_bytes = header.encode()?;
        Ok(Encryptor { schedule: Schedule::new(key, &header_bytes)?, header, header_bytes, next: 0 })
    }

    /// The header blob, the first [`HEADER_SIZE`] bytes of the file.
    pub fn header(&self) -> &[u8] {
        &self.header_bytes
    }

    /// Plaintext bytes the next chunk must have, or `None` when done.
    pub fn next_len(&self) -> Option<usize> {
        (self.next < self.header.chunk_count).then(|| self.header.plain_len(self.next))
    }

    /// Encrypts the next chunk, which must be exactly [`Encryptor::next_len`]
    /// bytes. Returns ciphertext ‖ tag.
    pub fn encrypt_chunk(&mut self, plaintext: &[u8]) -> Result<Vec<u8>> {
        let want = self.next_len().ok_or(Error::InvalidLength)?;
        if plaintext.len() != want {
            return Err(Error::InvalidLength);
        }
        let index = self.next;
        let nonce = self.schedule.nonce(index, index + 1 == self.header.chunk_count);
        let out = aes256gcm_seal(&self.schedule.key, &nonce, &self.schedule.ad, plaintext)?;
        self.next += 1;
        Ok(out)
    }

    /// True once every chunk was encrypted.
    pub fn is_finished(&self) -> bool {
        self.next == self.header.chunk_count
    }
}

/// Decrypts chunks of an encrypted file, in any order.
pub struct Decryptor {
    schedule: Schedule,
    header: Header,
}

impl Decryptor {
    /// `header` is the file's first [`HEADER_SIZE`] bytes.
    pub fn new(key: &FileKey, header: &[u8]) -> Result<Self> {
        let decoded = Header::decode(header)?;
        Ok(Decryptor { schedule: Schedule::new(key, header)?, header: decoded })
    }

    pub fn header(&self) -> &Header {
        &self.header
    }

    /// Encrypted bytes of chunk `index` (plaintext plus the tag).
    pub fn chunk_len(&self, index: u32) -> usize {
        self.header.plain_len(index) + TAG_SIZE
    }

    /// Opens chunk `index`. A chunk of the wrong length or from another
    /// position, file or key fails with [`Error::Authentication`].
    pub fn decrypt_chunk(&self, index: u32, chunk: &[u8]) -> Result<Zeroizing<Vec<u8>>> {
        if index >= self.header.chunk_count || chunk.len() != self.chunk_len(index) {
            return Err(Error::Authentication);
        }
        let nonce = self.schedule.nonce(index, index + 1 == self.header.chunk_count);
        aes256gcm_open(&self.schedule.key, &nonce, &self.schedule.ad, chunk)
    }
}

/// Encrypts a whole file held in memory.
pub fn encrypt(key: &FileKey, plaintext: &[u8]) -> Result<Vec<u8>> {
    let mut out = Vec::new();
    encrypt_stream(key, plaintext.len() as u64, &mut &plaintext[..], &mut out)?;
    Ok(out)
}

/// Decrypts a whole file held in memory.
pub fn decrypt(key: &FileKey, file: &[u8]) -> Result<Zeroizing<Vec<u8>>> {
    let mut out = Zeroizing::new(Vec::new());
    decrypt_stream(key, &mut &file[..], &mut *out, None)?;
    Ok(out)
}

/// What [`encrypt_stream`] produced.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Encrypted {
    /// SHA-256 of the whole encrypted file, for the message.
    pub digest: [u8; DIGEST_SIZE],
    /// Bytes written.
    pub encrypted_size: u64,
}

fn io(_: std::io::Error) -> Error {
    Error::Io
}

/// Reads exactly `buf.len()` bytes; `Ok(false)` if the input ended first.
fn read_full(reader: &mut dyn Read, buf: &mut [u8]) -> Result<bool> {
    let mut filled = 0;
    while filled < buf.len() {
        match reader.read(&mut buf[filled..]) {
            Ok(0) => return Ok(false),
            Ok(n) => filled += n,
            Err(e) if e.kind() == ErrorKind::Interrupted => {}
            Err(e) => return Err(io(e)),
        }
    }
    Ok(true)
}

fn at_end(reader: &mut dyn Read) -> Result<bool> {
    let mut one = [0u8; 1];
    loop {
        match reader.read(&mut one) {
            Ok(0) => return Ok(true),
            Ok(_) => return Ok(false),
            Err(e) if e.kind() == ErrorKind::Interrupted => {}
            Err(e) => return Err(io(e)),
        }
    }
}

/// Encrypts `size` bytes from `reader` into `writer`, one chunk at a time.
/// The reader must hold exactly `size` bytes ([`Error::InvalidLength`]
/// otherwise).
pub fn encrypt_stream(key: &FileKey, size: u64, reader: &mut dyn Read, writer: &mut dyn Write) -> Result<Encrypted> {
    let mut enc = Encryptor::new(key, size)?;
    let mut hash = Sha256::new();
    let mut written = 0u64;
    let mut emit = |bytes: &[u8], hash: &mut Sha256| -> Result<()> {
        hash.update(bytes);
        written += bytes.len() as u64;
        writer.write_all(bytes).map_err(io)
    };
    emit(&enc.header_bytes.clone(), &mut hash)?;
    let mut buf = Zeroizing::new(vec![0u8; CHUNK_SIZE]);
    while let Some(len) = enc.next_len() {
        if !read_full(reader, &mut buf[..len])? {
            return Err(Error::InvalidLength);
        }
        let chunk = enc.encrypt_chunk(&buf[..len])?;
        emit(&chunk, &mut hash)?;
    }
    if !at_end(reader)? {
        return Err(Error::InvalidLength);
    }
    writer.flush().map_err(io)?;
    Ok(Encrypted { digest: hash.finalize().into(), encrypted_size: written })
}

/// Decrypts an encrypted file from `reader` into `writer`; returns the
/// plaintext size. With `expected_digest`, the SHA-256 of everything read
/// must match it ([`Error::DigestMismatch`]).
///
/// Errors: a bad header or a file cut short or with bytes after the last
/// chunk: [`Error::Malformed`]; a chunk that does not authenticate (wrong
/// key, tampering, reordering): [`Error::Authentication`]. Every chunk
/// written has been authenticated, but the whole file is only known to be
/// complete and unchanged when this returns `Ok`.
pub fn decrypt_stream(
    key: &FileKey,
    reader: &mut dyn Read,
    writer: &mut dyn Write,
    expected_digest: Option<&[u8; DIGEST_SIZE]>,
) -> Result<u64> {
    let mut hash = Sha256::new();
    let mut header = [0u8; HEADER_SIZE];
    if !read_full(reader, &mut header)? {
        return Err(Error::Malformed);
    }
    hash.update(header);
    let dec = Decryptor::new(key, &header)?;
    let mut buf = vec![0u8; CHUNK_SIZE + TAG_SIZE];
    for index in 0..dec.header().chunk_count {
        let len = dec.chunk_len(index);
        if !read_full(reader, &mut buf[..len])? {
            return Err(Error::Malformed);
        }
        hash.update(&buf[..len]);
        let plain = dec.decrypt_chunk(index, &buf[..len])?;
        writer.write_all(&plain).map_err(io)?;
    }
    if !at_end(reader)? {
        return Err(Error::Malformed);
    }
    if let Some(expected) = expected_digest {
        let digest: [u8; DIGEST_SIZE] = hash.finalize().into();
        if !constant_time_eq(&digest, expected) {
            return Err(Error::DigestMismatch);
        }
    }
    writer.flush().map_err(io)?;
    Ok(dec.header().size)
}

/// SHA-256 of everything `reader` holds, read in chunks: lets a caller
/// check a downloaded file's digest before decrypting any of it.
pub fn digest_stream(reader: &mut dyn Read) -> Result<[u8; DIGEST_SIZE]> {
    let mut hash = Sha256::new();
    let mut buf = vec![0u8; CHUNK_SIZE];
    loop {
        match reader.read(&mut buf) {
            Ok(0) => return Ok(hash.finalize().into()),
            Ok(n) => hash.update(&buf[..n]),
            Err(e) if e.kind() == ErrorKind::Interrupted => {}
            Err(e) => return Err(io(e)),
        }
    }
}

/// Compares two digests in constant time.
pub fn digests_equal(a: &[u8; DIGEST_SIZE], b: &[u8; DIGEST_SIZE]) -> bool {
    constant_time_eq(a, b)
}

fn constant_time_eq(a: &[u8; 32], b: &[u8; 32]) -> bool {
    a.iter().zip(b).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::rng::OsRandom;

    fn key() -> FileKey {
        FileKey::generate(&mut OsRandom).unwrap()
    }

    fn data(n: usize) -> Vec<u8> {
        (0..n).map(|i| (i * 31 + 7) as u8).collect()
    }

    #[test]
    fn sizes() {
        for (size, count) in [(0u64, 1u32), (1, 1), (65_535, 1), (65_536, 1), (65_537, 2), (200_000, 4)] {
            let h = Header::for_size(size).unwrap();
            assert_eq!(h.chunk_count, count, "size {size}");
            let k = key();
            assert_eq!(encrypt(&k, &data(size as usize)).unwrap().len() as u64, h.encrypted_size());
        }
        assert_eq!(encrypted_size(0).unwrap(), 40);
        assert_eq!(encrypted_size(65_537).unwrap(), 24 + 65_537 + 32);
        // More than 2^32 chunks don't fit the header.
        assert_eq!(Header::for_size(u64::MAX), Err(Error::InvalidLength));
    }

    #[test]
    fn header_is_strict() {
        let good = Header::for_size(70_000).unwrap().encode().unwrap();
        assert_eq!(good.len(), HEADER_SIZE);
        assert_eq!(Header::decode(&good).unwrap(), Header { size: 70_000, chunk_count: 2 });
        // Wrong chunk size, a count that disagrees with the size, zero chunks.
        for (pos, value) in [(5usize, 0x02u8), (13, 0x03), (13, 0x00)] {
            let mut bad = good.clone();
            bad[pos] = value;
            assert_eq!(Header::decode(&bad), Err(Error::Malformed), "byte {pos}");
        }
        assert_eq!(Header::decode(&good[..23]), Err(Error::Malformed));
    }

    #[test]
    fn encryptor_refuses_wrong_chunk_lengths() {
        let k = key();
        let mut enc = Encryptor::new(&k, 70_000).unwrap();
        assert_eq!(enc.encrypt_chunk(&[0; 100]), Err(Error::InvalidLength));
        enc.encrypt_chunk(&[0; CHUNK_SIZE]).unwrap();
        assert!(!enc.is_finished());
        enc.encrypt_chunk(&[0; 70_000 - CHUNK_SIZE]).unwrap();
        assert!(enc.is_finished());
        assert_eq!(enc.encrypt_chunk(&[]), Err(Error::InvalidLength));
    }

    #[test]
    fn stream_needs_exactly_the_announced_size() {
        let k = key();
        let mut out = Vec::new();
        let short = data(10);
        assert_eq!(encrypt_stream(&k, 11, &mut &short[..], &mut out), Err(Error::InvalidLength));
        let mut out = Vec::new();
        assert_eq!(encrypt_stream(&k, 9, &mut &short[..], &mut out), Err(Error::InvalidLength));
    }
}
