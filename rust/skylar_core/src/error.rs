use core::fmt;

/// Errors from the core. Decryption failures stay coarse: callers learn that
/// a message did not authenticate, never why.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Error {
    /// An input had the wrong length or was empty where that is not allowed.
    InvalidLength,
    /// Authenticated decryption failed (wrong key, tampered data or nonce).
    Authentication,
    /// A signature did not verify.
    BadSignature,
    /// The operating system's random generator failed.
    Random,
    /// A blob did not decode (bad version, type, tags, lengths or values).
    Malformed,
    /// A bundle names a different user or device than expected.
    WrongIdentity,
    /// A bundle is validly signed, but by another key than the one pinned
    /// for that device. Show the user a "safety number changed" warning.
    SigningKeyChanged,
    /// A bundle or key has passed its expiry time.
    Expired,
    /// A handshake names a prekey this device no longer has.
    UnknownPrekey,
    /// A handshake's identity key is not the claimed initiator's.
    WrongInitiator,
    /// A Merkle path does not lead to the signed batch root.
    BadPath,
    /// An X25519 result was all zero (low-order public key).
    ZeroDh,
    /// A ratchet message names a post-quantum key this session no longer has.
    UnknownPqKey,
    /// A message counter is below the receiving chain: replay or duplicate.
    OldMessage,
    /// A message skips more than the allowed number of keys.
    TooManySkipped,
    /// The session cannot send yet (responder before its first receive).
    NoSendingChain,
    /// The sending counter is exhausted; start a new session.
    CounterExhausted,
    /// This handshake was already accepted once.
    Replay,
    /// An envelope carries nothing for this device.
    NotARecipient,
    /// No session with the sending device, and the envelope starts none.
    NoSession,
    /// The envelope starts a new session: pass the sender's bundle (fetched
    /// from the key directory) to accept it.
    InitiatorBundleNeeded,
    /// An attachment's SHA-256 is not the one the message announced.
    DigestMismatch,
    /// Reading or writing a stream failed.
    Io,
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            Error::InvalidLength => "invalid input length",
            Error::Authentication => "authentication failed",
            Error::BadSignature => "bad signature",
            Error::Random => "random generator failed",
            Error::Malformed => "malformed",
            Error::WrongIdentity => "wrong identity",
            Error::SigningKeyChanged => "signing key changed",
            Error::Expired => "expired",
            Error::UnknownPrekey => "unknown prekey",
            Error::WrongInitiator => "wrong initiator",
            Error::BadPath => "bad Merkle path",
            Error::ZeroDh => "zero DH",
            Error::UnknownPqKey => "unknown PQ key",
            Error::OldMessage => "old message",
            Error::TooManySkipped => "too many skipped",
            Error::NoSendingChain => "no sending chain",
            Error::CounterExhausted => "counter exhausted",
            Error::Replay => "handshake replayed",
            Error::NotARecipient => "not a recipient",
            Error::NoSession => "no session",
            Error::InitiatorBundleNeeded => "initiator bundle needed",
            Error::DigestMismatch => "digest mismatch",
            Error::Io => "I/O error",
        })
    }
}

impl std::error::Error for Error {}

pub type Result<T> = core::result::Result<T, Error>;
