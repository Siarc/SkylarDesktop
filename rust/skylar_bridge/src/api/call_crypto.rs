//! Call media keys for Dart, from the Skylar encryption core
//! (`rust/skylar_core`, module `call`). Byte buffers cross the bridge as
//! `Vec<u8>`; the Dart side hands keys to LiveKit and drops them.

use skylar_core::call::{self, CallSeed};
use zeroize::Zeroize;

/// LiveKit key provider ratchet salt every Skylar client must use.
#[flutter_rust_bridge::frb(sync)]
pub fn livekit_ratchet_salt() -> String {
    call::LIVEKIT_RATCHET_SALT.to_string()
}

/// A fresh 32-byte call seed for this sender.
#[flutter_rust_bridge::frb(sync)]
pub fn generate_call_seed() -> anyhow::Result<Vec<u8>> {
    Ok(CallSeed::generate()?.as_bytes().to_vec())
}

/// LiveKit key material for `seed` in call `call_id`, key slot `key_index`.
#[flutter_rust_bridge::frb(sync)]
pub fn derive_livekit_key(mut seed: Vec<u8>, call_id: String, key_index: u32) -> anyhow::Result<Vec<u8>> {
    let parsed = CallSeed::from_bytes(&seed);
    seed.zeroize();
    // The returned Vec goes to Dart, which wipes its copy after use.
    Ok(parsed?.livekit_key(call_id.as_bytes(), key_index)?.to_vec())
}

/// Random wait in milliseconds before this sender's next seed rotation
/// (30–60 s).
#[flutter_rust_bridge::frb(sync)]
pub fn next_rotation_delay_ms() -> anyhow::Result<u64> {
    Ok(call::next_rotation_delay()?.as_millis() as u64)
}
