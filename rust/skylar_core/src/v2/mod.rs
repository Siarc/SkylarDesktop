//! Message encryption, protocol v2: PQXDH with ML-KEM-768 and ML-DSA-65,
//! then a Double Ratchet with a periodic post-quantum step.
//!
//! Follows skylar-crypto's `docs/MESSAGE_CRYPTO_V2_DESIGN.md` and
//! `MESSAGE_CRYPTO_V2_FORMATS.md` (labels, encodings, state machine).
//! Byte compatibility with the C++ engine is not a goal right now; the
//! reference vectors are used where they match, as a correctness check.
//!
//! Apps use [`Device`] and [`Session`], and [`envelope`] to send one
//! message to many devices; the other modules are the layers underneath.

pub mod attachment;
pub mod device;
pub mod encoding;
pub mod envelope;
pub mod kdf;
pub mod keys;
pub mod padding;
pub mod ratchet;
pub mod session_start;

pub use device::{Device, Outgoing, Session};
pub use envelope::{Envelope, Opened, Recipient, RecipientEntry, SessionRecord};
pub use keys::{verify_bundle, BundleContent, ServedKey, VerifiedBundle, KIND_MLKEM768, KIND_X25519};
