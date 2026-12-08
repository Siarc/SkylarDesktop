//! Skylar end-to-end encryption core.
//!
//! Implements skylar-crypto's v2 protocol specification in Rust, meant to
//! become the single core for desktop, Android, iOS and web. Platform
//! bindings live outside this crate (`rust/skylar_bridge` for the Flutter
//! desktop app).
//!
//! - [`v2`]: message encryption (device keys, bundles, PQXDH, Double Ratchet
//!   with post-quantum steps). Apps use [`v2::Device`] and [`v2::Session`],
//!   and [`v2::envelope`] to send one message to many devices;
//!   [`v2::attachment`] encrypts files (chunked, streaming).
//! - [`call`]: call media keys for LiveKit.
//! - [`primitives`], [`pq`]: the cryptographic building blocks.
//!
//! Still to come: sealed sender, archives, local storage encryption.

pub mod call;
pub mod error;
pub mod pq;
pub mod primitives;
pub mod rng;
pub mod v2;

pub use error::{Error, Result};

/// Version of this crate.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

#[cfg(test)]
mod tests {
    #[test]
    fn has_a_version() {
        assert!(!super::VERSION.is_empty());
    }
}
