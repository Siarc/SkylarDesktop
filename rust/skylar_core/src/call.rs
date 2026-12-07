//! Call media keys: per-sender seeds and the LiveKit key derived from them.
//!
//! Same derivation as skylar-crypto's `src/key_schedule.cpp`, so desktop and
//! Android agree on every key:
//!
//! `K = HKDF-SHA256(salt = call id, ikm = seed, info = "skylar-call-livekit-v1|" || key_index as 4 bytes big-endian)`, 32 bytes.
//!
//! LiveKit's frame cryptor then derives the AES-256-GCM frame key from `K`
//! (HKDF, ratchet salt [`LIVEKIT_RATCHET_SALT`]). Rotation (decided
//! 2026-12-07): every sender makes a fresh seed every 30–60 s and on every
//! join and leave, and sends it to the others inside an encrypted message.

use core::time::Duration;

use zeroize::{Zeroize, ZeroizeOnDrop, Zeroizing};

use crate::error::{Error, Result};
use crate::primitives::{hkdf_sha256, random_bytes, KEY_SIZE};

pub const SEED_SIZE: usize = 32;

/// LiveKit key provider ratchet salt every Skylar client must use.
pub const LIVEKIT_RATCHET_SALT: &str = "SkylarCallFrameKey/v1";

/// Shortest and longest wait between two seed rotations of one sender.
pub const ROTATION_MIN: Duration = Duration::from_secs(30);
pub const ROTATION_MAX: Duration = Duration::from_secs(60);

const LABEL: &[u8] = b"skylar-call-livekit-v1|";

/// A sender's 32-byte call seed. Wiped when dropped.
#[derive(Clone, Zeroize, ZeroizeOnDrop)]
pub struct CallSeed([u8; SEED_SIZE]);

impl CallSeed {
    /// A fresh seed from the operating system's secure random generator.
    pub fn generate() -> Result<Self> {
        let mut seed = Self([0u8; SEED_SIZE]);
        random_bytes(&mut seed.0)?;
        Ok(seed)
    }

    /// A seed received from a peer (in a call invite, accept or key update).
    pub fn from_bytes(bytes: &[u8]) -> Result<Self> {
        if bytes.len() != SEED_SIZE {
            return Err(Error::InvalidLength);
        }
        let mut seed = Self([0u8; SEED_SIZE]);
        seed.0.copy_from_slice(bytes);
        Ok(seed)
    }

    pub fn as_bytes(&self) -> &[u8; SEED_SIZE] {
        &self.0
    }

    /// The LiveKit key material for this seed in call `call_id`, key slot
    /// `key_index`.
    pub fn livekit_key(&self, call_id: &[u8], key_index: u32) -> Result<Zeroizing<[u8; KEY_SIZE]>> {
        derive_livekit_key(&self.0, call_id, key_index)
    }
}

/// See the module documentation for the formula.
pub fn derive_livekit_key(
    seed: &[u8],
    call_id: &[u8],
    key_index: u32,
) -> Result<Zeroizing<[u8; KEY_SIZE]>> {
    if seed.len() != SEED_SIZE || call_id.is_empty() {
        return Err(Error::InvalidLength);
    }
    let mut info = [0u8; LABEL.len() + 4];
    info[..LABEL.len()].copy_from_slice(LABEL);
    info[LABEL.len()..].copy_from_slice(&key_index.to_be_bytes());
    let mut out = Zeroizing::new([0u8; KEY_SIZE]);
    hkdf_sha256(call_id, seed, &info, out.as_mut())?;
    Ok(out)
}

/// A random wait in [`ROTATION_MIN`, `ROTATION_MAX`] before the next seed
/// rotation, so participants of a group call do not rotate in lockstep.
pub fn next_rotation_delay() -> Result<Duration> {
    let mut b = [0u8; 8];
    random_bytes(&mut b)?;
    let span = (ROTATION_MAX - ROTATION_MIN).as_millis() as u64;
    Ok(ROTATION_MIN + Duration::from_millis(u64::from_le_bytes(b) % (span + 1)))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn kat_seed() -> CallSeed {
        let mut s = [0u8; SEED_SIZE];
        for (i, b) in s.iter_mut().enumerate() {
            *b = (i * 13 + 1) as u8;
        }
        CallSeed(s)
    }

    /// Known answers from skylar-crypto `tests/callcrypto_tests.cpp`
    /// (TestLiveKitKeys), computed there with an independent Python HKDF.
    const KAT0: [u8; 32] = [
        0xe9, 0x30, 0x76, 0x54, 0x60, 0x44, 0xa9, 0xaf, 0x93, 0xd7, 0x47, 0x4b, 0x6b, 0x75, 0x62, 0x2c,
        0x09, 0x54, 0x7e, 0x8c, 0x50, 0xed, 0x2f, 0x78, 0xaf, 0x40, 0x42, 0xd1, 0xaf, 0x16, 0xfc, 0x5c,
    ];
    const KAT1: [u8; 32] = [
        0xf8, 0x9f, 0xba, 0xb7, 0x1c, 0x6d, 0x85, 0xee, 0xb6, 0xb0, 0xad, 0x8d, 0xb9, 0xdd, 0xbe, 0xaa,
        0xe9, 0x1a, 0x55, 0x7a, 0xfa, 0xa0, 0xed, 0x38, 0xdb, 0x51, 0xec, 0xd6, 0x38, 0x82, 0x6d, 0x8e,
    ];

    #[test]
    fn matches_the_cpp_known_answers() {
        let seed = kat_seed();
        assert_eq!(*seed.livekit_key(b"call-1", 0).unwrap(), KAT0);
        assert_eq!(*seed.livekit_key(b"call-1", 1).unwrap(), KAT1);
    }

    #[test]
    fn separates_calls_and_rejects_bad_input() {
        let seed = kat_seed();
        assert_ne!(*seed.livekit_key(b"call-2", 0).unwrap(), KAT0);
        assert_eq!(derive_livekit_key(&[0u8; 31], b"call-1", 0).unwrap_err(), Error::InvalidLength);
        assert_eq!(derive_livekit_key(seed.as_bytes(), b"", 0).unwrap_err(), Error::InvalidLength);
        assert!(CallSeed::from_bytes(&[1u8; 33]).is_err());
    }

    #[test]
    fn fresh_seeds_differ_and_delays_stay_in_range() {
        assert_ne!(CallSeed::generate().unwrap().as_bytes(), CallSeed::generate().unwrap().as_bytes());
        for _ in 0..200 {
            let d = next_rotation_delay().unwrap();
            assert!(d >= ROTATION_MIN && d <= ROTATION_MAX);
        }
    }
}
