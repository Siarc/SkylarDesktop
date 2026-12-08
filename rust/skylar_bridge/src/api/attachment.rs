//! Attachment encryption for Dart, from the Skylar encryption core
//! (`skylar_core::v2::attachment`, format in docs/E2EE_ATTACHMENTS.md).
//!
//! Files go path to path and stream through Rust one 64 KiB chunk at a
//! time, so a large file never sits in memory. Decryption writes to
//! `<output>.part` and renames it to `output` only once the whole file has
//! authenticated and matched its digest; on any failure the partial file is
//! deleted.

use std::fs::{self, File};
use std::io::{BufReader, BufWriter};

use skylar_core::rng::OsRandom;
use skylar_core::v2::attachment::{self, FileKey, DIGEST_SIZE};
use skylar_core::Error as CoreError;
use zeroize::Zeroize;

/// What went wrong with an attachment.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AttachmentErrorKind {
    /// The encrypted file is not the one the message announced (digest).
    DigestMismatch,
    /// Wrong key, or a tampered, cut, reordered or malformed file.
    Corrupt,
    /// A key or digest of the wrong size, or a source file whose size
    /// changed while it was read.
    InvalidInput,
    /// Reading or writing a file failed.
    Io,
    /// The system random generator failed.
    Internal,
}

/// Error of the attachment calls. `reason` never contains keys or content.
#[derive(Debug, Clone)]
pub struct AttachmentError {
    pub kind: AttachmentErrorKind,
    pub reason: String,
}

impl std::fmt::Display for AttachmentError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{:?}: {}", self.kind, self.reason)
    }
}

impl std::error::Error for AttachmentError {}

impl AttachmentError {
    fn new(kind: AttachmentErrorKind, reason: impl Into<String>) -> Self {
        Self { kind, reason: reason.into() }
    }

    fn io(e: std::io::Error) -> Self {
        Self::new(AttachmentErrorKind::Io, e.kind().to_string())
    }
}

impl From<CoreError> for AttachmentError {
    fn from(e: CoreError) -> Self {
        let kind = match e {
            CoreError::DigestMismatch => AttachmentErrorKind::DigestMismatch,
            CoreError::Authentication | CoreError::Malformed => AttachmentErrorKind::Corrupt,
            CoreError::InvalidLength => AttachmentErrorKind::InvalidInput,
            CoreError::Io => AttachmentErrorKind::Io,
            _ => AttachmentErrorKind::Internal,
        };
        Self::new(kind, e.to_string())
    }
}

/// An encrypted file, ready to upload.
pub struct EncryptedAttachment {
    /// The file key (32 bytes). Secret: it goes only into the encrypted
    /// message.
    pub key: Vec<u8>,
    /// SHA-256 of the encrypted file (32 bytes).
    pub digest: Vec<u8>,
    /// Plaintext size in bytes.
    pub size: u64,
    /// Size of the encrypted file (what to upload).
    pub encrypted_size: u64,
}

/// Size of the encrypted file for a plaintext of `size` bytes.
#[flutter_rust_bridge::frb(sync)]
pub fn attachment_encrypted_size(size: u64) -> Result<u64, AttachmentError> {
    Ok(attachment::encrypted_size(size)?)
}

fn finish(writer: BufWriter<File>) -> Result<(), AttachmentError> {
    writer
        .into_inner()
        .map_err(|e| AttachmentError::io(e.into_error()))?
        .sync_all()
        .map_err(AttachmentError::io)
}

/// Encrypts `input` into `output` under a new random key.
pub fn encrypt_attachment_file(input: String, output: String) -> Result<EncryptedAttachment, AttachmentError> {
    let key = FileKey::generate(&mut OsRandom)?;
    let source = File::open(&input).map_err(AttachmentError::io)?;
    let size = source.metadata().map_err(AttachmentError::io)?.len();
    let result = (|| {
        let mut reader = BufReader::new(source);
        let mut writer = BufWriter::new(File::create(&output).map_err(AttachmentError::io)?);
        let done = attachment::encrypt_stream(&key, size, &mut reader, &mut writer)?;
        finish(writer)?;
        Ok(done)
    })();
    match result {
        Ok(done) => Ok(EncryptedAttachment {
            key: key.as_bytes().to_vec(),
            digest: done.digest.to_vec(),
            size,
            encrypted_size: done.encrypted_size,
        }),
        Err(e) => {
            let _ = fs::remove_file(&output);
            Err(e)
        }
    }
}

/// Decrypts `input` into `output`, checking `digest` (SHA-256 of `input`)
/// and every chunk. Returns the plaintext size. `output` appears only on
/// success.
pub fn decrypt_attachment_file(
    input: String,
    output: String,
    mut key: Vec<u8>,
    digest: Vec<u8>,
) -> Result<u64, AttachmentError> {
    let parsed = FileKey::from_bytes(&key);
    key.zeroize();
    let key = parsed?;
    let digest: [u8; DIGEST_SIZE] = digest
        .as_slice()
        .try_into()
        .map_err(|_| AttachmentError::new(AttachmentErrorKind::InvalidInput, "digest is not 32 bytes"))?;
    let part = format!("{output}.part");
    // The digest first: a file swapped or damaged on the server is reported
    // as such, before any of it is decrypted.
    let actual = attachment::digest_stream(&mut BufReader::new(File::open(&input).map_err(AttachmentError::io)?))?;
    if !attachment::digests_equal(&actual, &digest) {
        return Err(CoreError::DigestMismatch.into());
    }
    let result = (|| {
        let mut reader = BufReader::new(File::open(&input).map_err(AttachmentError::io)?);
        let mut writer = BufWriter::new(File::create(&part).map_err(AttachmentError::io)?);
        let size = attachment::decrypt_stream(&key, &mut reader, &mut writer, Some(&digest))?;
        finish(writer)?;
        fs::rename(&part, &output).map_err(AttachmentError::io)?;
        Ok(size)
    })();
    if result.is_err() {
        let _ = fs::remove_file(&part);
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;

    fn dir() -> std::path::PathBuf {
        let mut name = [0u8; 8];
        skylar_core::primitives::random_bytes(&mut name).unwrap();
        let hex: String = name.iter().map(|b| format!("{b:02x}")).collect();
        let d = std::env::temp_dir().join(format!("skylar-att-{hex}"));
        fs::create_dir_all(&d).unwrap();
        d
    }

    fn s(p: &std::path::Path) -> String {
        p.to_str().unwrap().to_string()
    }

    #[test]
    fn file_round_trip() {
        let d = dir();
        let plain: Vec<u8> = (0..200_001u32).map(|i| (i % 251) as u8).collect();
        fs::write(d.join("in"), &plain).unwrap();
        let enc = encrypt_attachment_file(s(&d.join("in")), s(&d.join("enc"))).unwrap();
        let file = fs::read(d.join("enc")).unwrap();
        assert_eq!(enc.size, plain.len() as u64);
        assert_eq!(enc.encrypted_size, file.len() as u64);
        assert_eq!(enc.encrypted_size, attachment_encrypted_size(enc.size).unwrap());
        assert_eq!(enc.digest, skylar_core::primitives::sha256(&file).to_vec());
        assert_ne!(&file[24..64], &plain[..40]);
        let out = s(&d.join("out"));
        let size = decrypt_attachment_file(s(&d.join("enc")), out, enc.key.clone(), enc.digest.clone()).unwrap();
        assert_eq!(size, plain.len() as u64);
        assert_eq!(fs::read(d.join("out")).unwrap(), plain);
        fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn failures_leave_no_output() {
        let d = dir();
        fs::write(d.join("in"), b"hello attachment").unwrap();
        let enc = encrypt_attachment_file(s(&d.join("in")), s(&d.join("enc"))).unwrap();
        let gone = |d: &std::path::Path| !d.join("out").exists() && !d.join("out.part").exists();

        let mut wrong = enc.digest.clone();
        wrong[0] ^= 1;
        let e = decrypt_attachment_file(s(&d.join("enc")), s(&d.join("out")), enc.key.clone(), wrong).unwrap_err();
        assert_eq!(e.kind, AttachmentErrorKind::DigestMismatch);
        assert!(gone(&d));

        let mut bad = fs::read(d.join("enc")).unwrap();
        bad[30] ^= 1;
        fs::write(d.join("bad"), &bad).unwrap();
        let digest = skylar_core::primitives::sha256(&bad).to_vec();
        let e = decrypt_attachment_file(s(&d.join("bad")), s(&d.join("out")), enc.key.clone(), digest).unwrap_err();
        assert_eq!(e.kind, AttachmentErrorKind::Corrupt);
        // The same damage against the original digest: reported as a mismatch.
        let e = decrypt_attachment_file(s(&d.join("bad")), s(&d.join("out")), enc.key.clone(), enc.digest.clone())
            .unwrap_err();
        assert_eq!(e.kind, AttachmentErrorKind::DigestMismatch);
        assert!(gone(&d));

        let e = decrypt_attachment_file(s(&d.join("enc")), s(&d.join("out")), vec![0; 31], enc.digest.clone())
            .unwrap_err();
        assert_eq!(e.kind, AttachmentErrorKind::InvalidInput);
        let Err(e) = encrypt_attachment_file(s(&d.join("missing")), s(&d.join("x"))) else {
            panic!("a missing file encrypted")
        };
        assert_eq!(e.kind, AttachmentErrorKind::Io);
        fs::remove_dir_all(d).unwrap();
    }
}
