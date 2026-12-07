//! Provides a few SASL mechanisms.

mod anonymous;
mod plain;
mod x_oauth2;

#[cfg(feature = "scram")]
mod scram;

pub use self::anonymous::Anonymous;
pub use self::plain::Plain;
pub use self::x_oauth2::XOAuth2;

#[cfg(feature = "scram")]
pub use self::scram::Scram;
