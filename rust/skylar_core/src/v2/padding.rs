//! Payload padding (FORMATS section 9, F5-D1): hides exact message sizes.
//!
//! `Pad(c) = BE32(len(c)) ‖ c ‖ zeros` up to the smallest of 64, 128, …,
//! 262144 bytes that fits `len(c) + 4`, else the next multiple of 262144.

use zeroize::Zeroizing;

use crate::error::{Error, Result};

const LARGEST_BUCKET: usize = 262_144;

fn bucket(n: usize) -> usize {
    let mut b = 64;
    while b < n && b < LARGEST_BUCKET {
        b *= 2;
    }
    if n <= b {
        b
    } else {
        n.div_ceil(LARGEST_BUCKET) * LARGEST_BUCKET
    }
}

pub fn pad(content: &[u8]) -> Result<Zeroizing<Vec<u8>>> {
    let len = u32::try_from(content.len()).map_err(|_| Error::InvalidLength)?;
    let total = bucket(content.len() + 4);
    let mut out = Zeroizing::new(Vec::with_capacity(total));
    out.extend_from_slice(&len.to_be_bytes());
    out.extend_from_slice(content);
    out.resize(total, 0);
    Ok(out)
}

/// Accepts only `Pad(c)` itself: length within the input, every padding byte
/// zero, the input exactly the bucket size.
pub fn unpad(padded: &[u8]) -> Result<Zeroizing<Vec<u8>>> {
    if padded.len() < 4 {
        return Err(Error::Malformed);
    }
    let len = u32::from_be_bytes(padded[..4].try_into().expect("4 bytes")) as usize;
    if len > padded.len() - 4 || padded.len() != bucket(len + 4) || padded[4 + len..].iter().any(|&b| b != 0) {
        return Err(Error::Malformed);
    }
    Ok(Zeroizing::new(padded[4..4 + len].to_vec()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn buckets() {
        assert_eq!(pad(b"").unwrap().len(), 64);
        assert_eq!(pad(&[1; 60]).unwrap().len(), 64);
        assert_eq!(pad(&[1; 61]).unwrap().len(), 128);
        assert_eq!(pad(&[1; 262_140]).unwrap().len(), 262_144);
        assert_eq!(pad(&[1; 262_141]).unwrap().len(), 524_288);
    }

    #[test]
    fn round_trip_and_strictness() {
        for n in [0usize, 1, 59, 60, 61, 1000, 300_000] {
            let c: Vec<u8> = (0..n).map(|i| i as u8).collect();
            let p = pad(&c).unwrap();
            assert_eq!(&*unpad(&p).unwrap(), &c);
        }
        let mut p = pad(b"hi").unwrap();
        p[10] = 1;
        assert!(unpad(&p).is_err(), "non-zero padding");
        let p = pad(b"hi").unwrap();
        assert!(unpad(&p[..63]).is_err(), "wrong size");
    }
}
