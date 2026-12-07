//! Skylar end-to-end encryption core.
//!
//! A Rust port of skylar-crypto's C++ v2 engine, meant to become the single
//! core for desktop, Android, iOS and web. Platform bindings live outside
//! this crate (`rust/skylar_bridge` for the Flutter desktop app).
//!
//! Port order (docs/NEXT_STEPS.md, phase 1): primitives, identity and
//! bundles, PQXDH and the Double Ratchet, envelope, groups, attachments,
//! local at rest and archives, call key schedule.

pub mod call;
pub mod error;
pub mod primitives;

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
