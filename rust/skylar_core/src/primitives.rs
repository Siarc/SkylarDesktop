//! Cryptographic primitives used by the protocol, as thin wrappers over the
//! audited crates. Byte-compatible with skylar-crypto's `src/crypto.cpp` and
//! `src/pq_ec.cpp` (checked against `tests/vectors/v1/primitives.txt`).

use aes_gcm::aead::{Aead, Payload};
use aes_gcm::KeyInit;
use aes_gcm::{Aes256Gcm, Nonce};
use hkdf::Hkdf;
use hmac::{Hmac, Mac};
use sha2::{Digest, Sha256};
use zeroize::Zeroizing;

use crate::error::{Error, Result};

pub const KEY_SIZE: usize = 32;
pub const NONCE_SIZE: usize = 12;
pub const TAG_SIZE: usize = 16;

/// Fills `out` from the operating system's secure random generator.
pub fn random_bytes(out: &mut [u8]) -> Result<()> {
    getrandom::fill(out).map_err(|_| Error::Random)
}

pub fn sha256(data: &[u8]) -> [u8; 32] {
    Sha256::digest(data).into()
}

pub fn hmac_sha256(key: &[u8], data: &[u8]) -> [u8; 32] {
    let mut mac = <Hmac<Sha256> as KeyInit>::new_from_slice(key).expect("HMAC accepts any key length");
    mac.update(data);
    mac.finalize().into_bytes().into()
}

/// HKDF-SHA256 (RFC 5869). An empty `salt` means a zero-filled salt, as in
/// the C++ core and BouncyCastle.
pub fn hkdf_sha256(salt: &[u8], ikm: &[u8], info: &[u8], out: &mut [u8]) -> Result<()> {
    let salt = if salt.is_empty() { None } else { Some(salt) };
    Hkdf::<Sha256>::new(salt, ikm)
        .expand(info, out)
        .map_err(|_| Error::InvalidLength)
}

/// AES-256-GCM encryption. Returns ciphertext followed by the 16-byte tag.
pub fn aes256gcm_seal(
    key: &[u8; KEY_SIZE],
    nonce: &[u8; NONCE_SIZE],
    ad: &[u8],
    plaintext: &[u8],
) -> Result<Vec<u8>> {
    let cipher = Aes256Gcm::new(key.into());
    cipher
        .encrypt(&Nonce::from(*nonce), Payload { msg: plaintext, aad: ad })
        .map_err(|_| Error::InvalidLength)
}

/// AES-256-GCM decryption of ciphertext followed by the 16-byte tag.
pub fn aes256gcm_open(
    key: &[u8; KEY_SIZE],
    nonce: &[u8; NONCE_SIZE],
    ad: &[u8],
    ciphertext_and_tag: &[u8],
) -> Result<Zeroizing<Vec<u8>>> {
    if ciphertext_and_tag.len() < TAG_SIZE {
        return Err(Error::InvalidLength);
    }
    let cipher = Aes256Gcm::new(key.into());
    cipher
        .decrypt(&Nonce::from(*nonce), Payload { msg: ciphertext_and_tag, aad: ad })
        .map(Zeroizing::new)
        .map_err(|_| Error::Authentication)
}

/// X25519 public key for a private key. The private key may be unclamped;
/// clamping happens inside, as RFC 7748 requires.
pub fn x25519_public(private: &[u8; 32]) -> [u8; 32] {
    let k = Zeroizing::new(*private);
    x25519_dalek::x25519(*k, x25519_dalek::X25519_BASEPOINT_BYTES)
}

/// X25519 shared secret. Like protocol v1, an all-zero result (low-order
/// public key) is returned, not rejected; the protocol layer decides.
pub fn x25519(private: &[u8; 32], public: &[u8; 32]) -> Zeroizing<[u8; 32]> {
    let k = Zeroizing::new(*private);
    Zeroizing::new(x25519_dalek::x25519(*k, *public))
}

pub fn ed25519_public(seed: &[u8; 32]) -> [u8; 32] {
    ed25519_dalek::SigningKey::from_bytes(seed).verifying_key().to_bytes()
}

/// Deterministic Ed25519 signature (RFC 8032).
pub fn ed25519_sign(seed: &[u8; 32], message: &[u8]) -> [u8; 64] {
    use ed25519_dalek::Signer;
    ed25519_dalek::SigningKey::from_bytes(seed).sign(message).to_bytes()
}

pub fn ed25519_verify(public: &[u8; 32], message: &[u8], signature: &[u8; 64]) -> Result<()> {
    let key = ed25519_dalek::VerifyingKey::from_bytes(public).map_err(|_| Error::BadSignature)?;
    let sig = ed25519_dalek::Signature::from_bytes(signature);
    key.verify_strict(message, &sig).map_err(|_| Error::BadSignature)
}
