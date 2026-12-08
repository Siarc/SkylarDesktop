//! Attachments through the public API: round trips at every chunk boundary,
//! streaming, and every way a file can be damaged or swapped.

use skylar_core::primitives::sha256;
use skylar_core::rng::OsRandom;
use skylar_core::v2::attachment::{
    decrypt, decrypt_stream, digest_stream, digests_equal, encrypt, encrypt_stream, encrypted_size, Decryptor, Encryptor, FileKey, Header, CHUNK_SIZE,
    HEADER_SIZE,
};
use skylar_core::Error;

const TAG: usize = 16;

fn key() -> FileKey {
    FileKey::generate(&mut OsRandom).unwrap()
}

fn data(n: usize) -> Vec<u8> {
    let mut out = vec![0u8; n];
    skylar_core::primitives::random_bytes(&mut out).unwrap();
    out
}

fn chunk_range(file_size: usize, index: usize) -> std::ops::Range<usize> {
    let start = HEADER_SIZE + index * (CHUNK_SIZE + TAG);
    let header = Header::for_size(file_size as u64).unwrap();
    start..start + header.plain_len(index as u32) + TAG
}

#[test]
fn round_trip_at_every_boundary() {
    for n in [0, 1, 15, 16, 17, 65_535, 65_536, 65_537, 131_072, 131_073, 300_000] {
        let k = key();
        let plain = data(n);
        let file = encrypt(&k, &plain).unwrap();
        assert_eq!(file.len() as u64, encrypted_size(n as u64).unwrap(), "size {n}");
        if n >= 16 {
            assert_ne!(&file[HEADER_SIZE..HEADER_SIZE + 16], &plain[..16], "ciphertext differs ({n})");
        }
        assert_eq!(&*decrypt(&k, &file).unwrap(), &plain, "size {n}");
    }
}

#[test]
fn same_file_twice_gives_different_bytes() {
    let plain = data(1000);
    assert_ne!(encrypt(&key(), &plain).unwrap(), encrypt(&key(), &plain).unwrap());
}

#[test]
fn streaming_matches_whole_and_reports_the_digest() {
    let k = key();
    let plain = data(5 * CHUNK_SIZE + 123);
    let mut out = Vec::new();
    let done = encrypt_stream(&k, plain.len() as u64, &mut &plain[..], &mut out).unwrap();
    assert_eq!(done.encrypted_size, out.len() as u64);
    assert_eq!(done.digest, sha256(&out));
    assert_eq!(out, encrypt(&k, &plain).unwrap());
    let mut back = Vec::new();
    let size = decrypt_stream(&k, &mut &out[..], &mut back, Some(&done.digest)).unwrap();
    assert_eq!(size, plain.len() as u64);
    assert_eq!(back, plain);
}

/// A reader that returns at most 1000 bytes per call (short reads).
struct Trickle<'a>(&'a [u8]);

impl std::io::Read for Trickle<'_> {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        let n = buf.len().min(self.0.len()).min(1000);
        buf[..n].copy_from_slice(&self.0[..n]);
        self.0 = &self.0[n..];
        Ok(n)
    }
}

#[test]
fn short_reads_are_fine() {
    let k = key();
    let plain = data(2 * CHUNK_SIZE + 5);
    let mut out = Vec::new();
    encrypt_stream(&k, plain.len() as u64, &mut Trickle(&plain), &mut out).unwrap();
    let mut back = Vec::new();
    decrypt_stream(&k, &mut Trickle(&out), &mut back, None).unwrap();
    assert_eq!(back, plain);
}

#[test]
fn chunks_open_in_any_order() {
    let k = key();
    let plain = data(3 * CHUNK_SIZE + 10);
    let file = encrypt(&k, &plain).unwrap();
    let dec = Decryptor::new(&k, &file[..HEADER_SIZE]).unwrap();
    for i in (0..4).rev() {
        let part = dec.decrypt_chunk(i as u32, &file[chunk_range(plain.len(), i)]).unwrap();
        let start = i * CHUNK_SIZE;
        assert_eq!(&*part, &plain[start..(start + CHUNK_SIZE).min(plain.len())]);
    }
}

#[test]
fn every_byte_is_protected() {
    // Two chunks, the second short: flipping a bit anywhere fails.
    let k = key();
    let plain = data(CHUNK_SIZE + 40);
    let file = encrypt(&k, &plain).unwrap();
    let digest = sha256(&file);
    let positions: Vec<usize> = (0..HEADER_SIZE)
        .chain((HEADER_SIZE..file.len()).step_by(97))
        .chain([HEADER_SIZE + CHUNK_SIZE + TAG - 1, HEADER_SIZE + CHUNK_SIZE + TAG, file.len() - 1])
        .collect();
    for pos in positions {
        let mut bad = file.clone();
        bad[pos] ^= 0x01;
        assert!(decrypt(&k, &bad).is_err(), "byte {pos} accepted");
        let mut sink = Vec::new();
        assert!(decrypt_stream(&k, &mut &bad[..], &mut sink, Some(&digest)).is_err(), "byte {pos} accepted (stream)");
    }
}

#[test]
fn wrong_key_fails() {
    let plain = data(5000);
    let file = encrypt(&key(), &plain).unwrap();
    assert_eq!(decrypt(&key(), &file).unwrap_err(), Error::Authentication);
}

#[test]
fn truncation_fails() {
    let k = key();
    let plain = data(3 * CHUNK_SIZE);
    let file = encrypt(&k, &plain).unwrap();
    // Cut at a chunk boundary, inside a chunk, inside the header, to nothing.
    for len in [HEADER_SIZE + 2 * (CHUNK_SIZE + TAG), HEADER_SIZE + CHUNK_SIZE, 10, 0, file.len() - 1] {
        assert!(decrypt(&k, &file[..len]).is_err(), "cut at {len} accepted");
    }
    // Dropping the last chunk and rewriting the header to match fails too:
    // the header is bound into every chunk, and the new "last" chunk was not
    // sealed as the last one.
    let mut forged = Header::for_size(2 * CHUNK_SIZE as u64).unwrap().encode().unwrap();
    forged.extend_from_slice(&file[HEADER_SIZE..HEADER_SIZE + 2 * (CHUNK_SIZE + TAG)]);
    assert_eq!(decrypt(&k, &forged).unwrap_err(), Error::Authentication);
}

#[test]
fn extra_bytes_fail() {
    let k = key();
    let mut file = encrypt(&k, &data(100)).unwrap();
    file.push(0);
    assert_eq!(decrypt(&k, &file).unwrap_err(), Error::Malformed);
}

#[test]
fn reordered_and_spliced_chunks_fail() {
    let k = key();
    let plain = data(3 * CHUNK_SIZE);
    let file = encrypt(&k, &plain).unwrap();
    let (a, b) = (chunk_range(plain.len(), 0), chunk_range(plain.len(), 1));

    let mut swapped = file.clone();
    swapped[a.clone()].copy_from_slice(&file[b.clone()]);
    swapped[b].copy_from_slice(&file[a.clone()]);
    assert_eq!(decrypt(&k, &swapped).unwrap_err(), Error::Authentication);

    // A chunk from another file (every file has its own key) fails.
    let foreign = encrypt(&key(), &data(3 * CHUNK_SIZE)).unwrap();
    let mut spliced = file.clone();
    spliced[a.clone()].copy_from_slice(&foreign[a.clone()]);
    assert_eq!(decrypt(&k, &spliced).unwrap_err(), Error::Authentication);

    // A chunk opened at another index fails.
    let dec = Decryptor::new(&k, &file[..HEADER_SIZE]).unwrap();
    assert_eq!(dec.decrypt_chunk(1, &file[a]).unwrap_err(), Error::Authentication);
}

#[test]
fn a_reheaded_file_fails() {
    // The same chunks under a header with another size but the same count.
    let k = key();
    let plain = data(CHUNK_SIZE + 100);
    let file = encrypt(&k, &plain).unwrap();
    let mut bad = Header::for_size(CHUNK_SIZE as u64 + 99).unwrap().encode().unwrap();
    bad.extend_from_slice(&file[HEADER_SIZE..file.len() - 1]);
    assert!(decrypt(&k, &bad).is_err());
}

#[test]
fn digest_mismatch_is_reported() {
    let k = key();
    let file = encrypt(&k, &data(1000)).unwrap();
    let mut wrong = sha256(&file);
    wrong[0] ^= 1;
    let mut sink = Vec::new();
    assert_eq!(decrypt_stream(&k, &mut &file[..], &mut sink, Some(&wrong)).unwrap_err(), Error::DigestMismatch);
}

#[test]
fn encryptor_by_hand() {
    let k = key();
    let plain = data(CHUNK_SIZE * 2 + 1);
    let mut enc = Encryptor::new(&k, plain.len() as u64).unwrap();
    let mut file = enc.header().to_vec();
    let mut offset = 0;
    while let Some(len) = enc.next_len() {
        file.extend(enc.encrypt_chunk(&plain[offset..offset + len]).unwrap());
        offset += len;
    }
    assert!(enc.is_finished());
    assert_eq!(&*decrypt(&k, &file).unwrap(), &plain);
}

#[test]
fn empty_file() {
    let k = key();
    let file = encrypt(&k, &[]).unwrap();
    assert_eq!(file.len(), HEADER_SIZE + TAG);
    assert!(decrypt(&k, &file).unwrap().is_empty());
    assert!(decrypt(&k, &file[..HEADER_SIZE]).is_err());
}

#[test]
fn large_file_streams() {
    // 20 MiB + 1 through the streaming API.
    let k = key();
    let n = 20 * 1024 * 1024 + 1;
    let plain = data(n);
    let mut out = Vec::with_capacity(n + 8192);
    let done = encrypt_stream(&k, n as u64, &mut &plain[..], &mut out).unwrap();
    assert_eq!(out.len() as u64, encrypted_size(n as u64).unwrap());
    let mut back = Vec::with_capacity(n);
    decrypt_stream(&k, &mut &out[..], &mut back, Some(&done.digest)).unwrap();
    assert!(back == plain);
}

#[test]
fn key_sizes() {
    assert_eq!(FileKey::from_bytes(&[0; 31]).err(), Some(Error::InvalidLength));
    assert!(FileKey::from_bytes(&[0; 32]).is_ok());
}

#[test]
fn digest_stream_matches() {
    let k = key();
    let mut file = Vec::new();
    let done = encrypt_stream(&k, 200_000, &mut &data(200_000)[..], &mut file).unwrap();
    let digest = digest_stream(&mut Trickle(&file)).unwrap();
    assert_eq!(digest, done.digest);
    assert!(digests_equal(&digest, &done.digest));
    file[5] ^= 1;
    assert!(!digests_equal(&digest_stream(&mut &file[..]).unwrap(), &done.digest));
}
