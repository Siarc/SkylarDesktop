use core::fmt;

/// Errors from the core. Deliberately coarse: callers must not learn why a
/// decryption failed beyond "it did not authenticate".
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
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            Error::InvalidLength => "invalid input length",
            Error::Authentication => "authentication failed",
            Error::BadSignature => "bad signature",
            Error::Random => "random generator failed",
        })
    }
}

impl std::error::Error for Error {}

pub type Result<T> = core::result::Result<T, Error>;
