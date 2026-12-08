//! Randomness source. Production uses the operating system's generator; tests
//! inject a fixed byte stream to reproduce the reference vectors. Every
//! protocol function documents the order in which it draws bytes.

use zeroize::Zeroizing;

use crate::error::{Error, Result};

/// A source of random bytes.
pub trait Random {
    fn fill(&mut self, out: &mut [u8]) -> Result<()>;
}

/// The operating system's secure random generator.
#[derive(Debug, Default, Clone, Copy)]
pub struct OsRandom;

impl Random for OsRandom {
    fn fill(&mut self, out: &mut [u8]) -> Result<()> {
        getrandom::fill(out).map_err(|_| Error::Random)
    }
}

pub(crate) fn draw32(rng: &mut dyn Random) -> Result<Zeroizing<[u8; 32]>> {
    let mut out = Zeroizing::new([0u8; 32]);
    rng.fill(out.as_mut())?;
    Ok(out)
}
