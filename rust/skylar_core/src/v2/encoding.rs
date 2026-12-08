//! Canonical blob encoding (MESSAGE_CRYPTO_V2_FORMATS section 1).
//!
//! Every blob is `0x02 ‖ type ‖ field*`, each field `tag ‖ LEB128 length ‖
//! value`. Decoders reject: another version or type, tags not strictly
//! increasing, unknown tags, sizes outside the schema, missing required
//! fields, non-minimal or over-long lengths, trailing bytes, oversized blobs.

use std::collections::BTreeMap;

use zeroize::Zeroize;

use crate::error::{Error, Result};

pub const VERSION: u8 = 0x02;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum BlobType {
    Bundle = 0x01,
    PrekeyBatch = 0x02,
    Handshake = 0x03,
    RatchetMessage = 0x04,
    SessionState = 0x05,
    ArchiveHeader = 0x0B,
    AttachmentHeader = 0x0C,
    DeviceKeys = 0x0D,
    // Skylar extensions (not in skylar-crypto's FORMATS table): the
    // multi-device envelope, see `envelope.rs`.
    Envelope = 0x20,
    EnvelopeRecipient = 0x21,
    SessionRecord = 0x22,
}

const MIB: usize = 1 << 20;

/// `(min size, max size, required)` per tag, and the total size limit.
struct Schema {
    limit: usize,
    fields: &'static [(u8, usize, usize, bool)],
}

fn schema(ty: BlobType) -> Schema {
    match ty {
        BlobType::Bundle => Schema {
            limit: 16 * 1024,
            fields: &[
                (1, 1, 1024, true),
                (2, 1, 256, true),
                (3, 32, 32, true),
                (4, 1952, 1952, true),
                (5, 52, 52, true),
                (6, 1204, 1204, true),
                (7, 1228, 1228, true),
                (8, 3309, 3309, true),
            ],
        },
        BlobType::PrekeyBatch => Schema {
            limit: 2 * MIB,
            fields: &[
                (1, 4, 4, true),
                (2, 1, 1, true),
                (3, 2, 2, true),
                (4, 36, MIB, true),
                (5, 32, 32, true),
                (6, 3309, 3309, true),
            ],
        },
        BlobType::Handshake => Schema {
            limit: 8 * 1024,
            fields: &[
                (1, 32, 32, true),
                (2, 32, 32, true),
                (3, 1088, 1088, true),
                (4, 4, 4, true),
                (5, 5, 5, true),
                (6, 4, 4, false),
                (7, 1184, 1184, true),
                (8, 3309, 3309, true),
            ],
        },
        BlobType::RatchetMessage => Schema {
            limit: 32 * MIB + 4096,
            fields: &[
                (1, 32, 32, true),
                (2, 4, 4, true),
                (3, 4, 4, true),
                (4, 2280, 2280, false),
                (5, 16, 32 * MIB + 16, true),
            ],
        },
        BlobType::SessionState => Schema {
            limit: 256 * 1024,
            fields: &[
                (1, 1, 16384, true),
                (2, 32, 32, true),
                (3, 32, 32, true),
                (4, 32, 32, true),
                (5, 32, 32, false),
                (6, 32, 32, false),
                (7, 4, 4, true),
                (8, 4, 4, true),
                (9, 32, 32, false),
                (10, 4, 4, true),
                (11, 68, 68 * 2000, false),
                (12, 1184, 1184, false),
                (13, 2408, 4816, false),
                (14, 2280, 2280, false),
                (15, 4, 4, true),
                (16, 8, 8, true),
                (17, 1, 1, true),
                (18, 1, 8192, false),
            ],
        },
        BlobType::ArchiveHeader => Schema {
            limit: 64,
            fields: &[(1, 1, 1, true), (2, 16, 16, true), (3, 12, 12, true)],
        },
        BlobType::AttachmentHeader => Schema {
            limit: 64,
            fields: &[(1, 4, 4, true), (2, 4, 4, true), (3, 8, 8, true)],
        },
        // FORMATS section 3 "DeviceKeys". Never leaves the device.
        BlobType::DeviceKeys => Schema {
            limit: 8 * MIB,
            fields: &[
                (1, 1, 1024, true),
                (2, 1, 256, true),
                (3, 32, 32, true),
                (4, 4032, 4032, true),
                (5, 52, 52 * 8, true),
                (6, 2420, 2420 * 8, true),
                (7, 2444, 2444 * 4, true),
                (8, 36, 36 * 2000, false),
                (9, 2404, 2404 * 2000, false),
                (10, 4, 4, true),
                (11, 4, 4, true),
                (12, 5, 16 * 1024 * 8, true),
                (13, 32, 32 * 4096, false),
            ],
        },
        // Skylar envelope (envelope.rs). Recipients: BE32 length ‖ blob 0x21,
        // each; content: AES-256-GCM(Pad(content)) ‖ tag.
        BlobType::Envelope => Schema {
            limit: 16 * MIB,
            fields: &[
                (1, 1, 1024, true),
                (2, 1, 256, true),
                (3, 1, 1024, true),
                (4, 32, 32, true),
                (5, 4, 16 * MIB, true),
                (6, 64 + 16, 262_144 + 16, true),
            ],
        },
        BlobType::EnvelopeRecipient => Schema {
            limit: 20 * 1024,
            fields: &[(1, 1, 1024, true), (2, 1, 256, true), (3, 1, 8192, false), (4, 1, 8192, true)],
        },
        // Sessions with one peer device, active first: BE32 length ‖ blob
        // 0x05, each.
        BlobType::SessionRecord => Schema {
            limit: MIB,
            fields: &[(1, 4, MIB - 16, true)],
        },
    }
}

/// Decoded fields by tag. Values are wiped on drop, since some blobs (session
/// state, device keys) carry private keys.
#[derive(Default, Clone)]
pub struct Fields(BTreeMap<u8, Vec<u8>>);

impl Drop for Fields {
    fn drop(&mut self) {
        for v in self.0.values_mut() {
            v.zeroize();
        }
    }
}

impl core::fmt::Debug for Fields {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.debug_list().entries(self.0.keys()).finish()
    }
}

impl Fields {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn set(&mut self, tag: u8, value: impl Into<Vec<u8>>) {
        self.0.insert(tag, value.into());
    }

    pub fn get(&self, tag: u8) -> Option<&[u8]> {
        self.0.get(&tag).map(Vec::as_slice)
    }

    /// A field the schema marks as required (decode guarantees it).
    pub fn req(&self, tag: u8) -> Result<&[u8]> {
        self.get(tag).ok_or(Error::Malformed)
    }

    pub fn has(&self, tag: u8) -> bool {
        self.0.contains_key(&tag)
    }

    pub fn remove(&mut self, tag: u8) {
        if let Some(mut v) = self.0.remove(&tag) {
            v.zeroize();
        }
    }

    /// A copy holding only the tags `from..=to`.
    pub fn range(&self, from: u8, to: u8) -> Fields {
        let mut out = Fields::new();
        for (k, v) in self.0.range(from..=to) {
            out.0.insert(*k, v.clone());
        }
        out
    }
}

/// Unsigned LEB128 as used for field lengths (at most 4 bytes).
pub fn leb128(n: usize) -> Result<Vec<u8>> {
    let mut out = Vec::new();
    put_leb128(&mut out, n)?;
    Ok(out)
}

fn put_leb128(out: &mut Vec<u8>, mut n: usize) -> Result<()> {
    if n >= 1 << 28 {
        return Err(Error::InvalidLength);
    }
    loop {
        let b = (n & 0x7F) as u8;
        n >>= 7;
        out.push(if n != 0 { b | 0x80 } else { b });
        if n == 0 {
            return Ok(());
        }
    }
}

fn read_leb128(buf: &[u8], pos: usize) -> Result<(usize, usize)> {
    let mut value = 0usize;
    for i in 0..4 {
        let b = *buf.get(pos + i).ok_or(Error::Malformed)?;
        value |= ((b & 0x7F) as usize) << (7 * i);
        if b & 0x80 == 0 {
            if i > 0 && b == 0 {
                return Err(Error::Malformed);
            }
            return Ok((value, pos + i + 1));
        }
    }
    Err(Error::Malformed)
}

fn write(ty: BlobType, fields: &Fields, check_required: bool) -> Result<Vec<u8>> {
    let s = schema(ty);
    let mut out = vec![VERSION, ty as u8];
    for (tag, value) in &fields.0 {
        let (_, lo, hi, _) = s
            .fields
            .iter()
            .find(|f| f.0 == *tag)
            .ok_or(Error::Malformed)?;
        if value.len() < *lo || value.len() > *hi {
            return Err(Error::InvalidLength);
        }
        out.push(*tag);
        put_leb128(&mut out, value.len())?;
        out.extend_from_slice(value);
    }
    if check_required {
        for (tag, _, _, required) in s.fields {
            if *required && !fields.has(*tag) {
                return Err(Error::Malformed);
            }
        }
        if out.len() > s.limit {
            return Err(Error::InvalidLength);
        }
    }
    Ok(out)
}

/// `blob(type, fields)`: validates against the schema, tags in order.
pub fn encode(ty: BlobType, fields: &Fields) -> Result<Vec<u8>> {
    write(ty, fields, true)
}

/// The signed and AD forms ("fields 1–7"): same bytes, no required check.
pub fn encode_partial(ty: BlobType, fields: &Fields) -> Result<Vec<u8>> {
    write(ty, fields, false)
}

pub fn decode(buf: &[u8], ty: BlobType) -> Result<Fields> {
    let s = schema(ty);
    if buf.len() < 2 || buf[0] != VERSION || buf[1] != ty as u8 || buf.len() > s.limit {
        return Err(Error::Malformed);
    }
    let mut fields = Fields::new();
    let (mut pos, mut last) = (2usize, 0u8);
    while pos < buf.len() {
        let tag = buf[pos];
        pos += 1;
        if tag <= last {
            return Err(Error::Malformed);
        }
        let (_, lo, hi, _) = s
            .fields
            .iter()
            .find(|f| f.0 == tag)
            .ok_or(Error::Malformed)?;
        let (n, next) = read_leb128(buf, pos)?;
        pos = next;
        if n > buf.len() - pos || n < *lo || n > *hi {
            return Err(Error::Malformed);
        }
        fields.set(tag, &buf[pos..pos + n]);
        pos += n;
        last = tag;
    }
    for (tag, _, _, required) in s.fields {
        if *required && !fields.has(*tag) {
            return Err(Error::Malformed);
        }
    }
    Ok(fields)
}

/// Appends `LP(x) = BE16(len(x)) ‖ x` (KDF inputs and AD only, never wire).
pub(crate) fn be16_lp(out: &mut Vec<u8>, x: &[u8]) {
    out.extend_from_slice(&(x.len() as u16).to_be_bytes());
    out.extend_from_slice(x);
}

pub(crate) fn be32(v: u32) -> [u8; 4] {
    v.to_be_bytes()
}

pub(crate) fn be64(v: u64) -> [u8; 8] {
    v.to_be_bytes()
}

pub(crate) fn read_be32(b: &[u8]) -> Result<u32> {
    Ok(u32::from_be_bytes(b.get(..4).ok_or(Error::Malformed)?.try_into().map_err(|_| Error::Malformed)?))
}

pub(crate) fn read_be64(b: &[u8]) -> Result<u64> {
    Ok(u64::from_be_bytes(b.get(..8).ok_or(Error::Malformed)?.try_into().map_err(|_| Error::Malformed)?))
}

pub(crate) fn arr32(b: &[u8]) -> Result<[u8; 32]> {
    b.try_into().map_err(|_| Error::Malformed)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn handshake_like() -> Fields {
        let mut f = Fields::new();
        f.set(1, [1u8; 32]);
        f.set(2, [2u8; 32]);
        f.set(3, vec![3u8; 1088]);
        f.set(4, [0u8; 4]);
        f.set(5, [1u8; 5]);
        f.set(7, vec![7u8; 1184]);
        f.set(8, vec![8u8; 3309]);
        f
    }

    #[test]
    fn round_trip() {
        let blob = encode(BlobType::Handshake, &handshake_like()).unwrap();
        let back = decode(&blob, BlobType::Handshake).unwrap();
        assert_eq!(back.get(3).unwrap(), &[3u8; 1088][..]);
        assert!(!back.has(6));
    }

    #[test]
    fn rejects_bad_blobs() {
        let blob = encode(BlobType::Handshake, &handshake_like()).unwrap();
        assert!(decode(&blob, BlobType::Bundle).is_err(), "type");
        let mut v = blob.clone();
        v[0] = 1;
        assert!(decode(&v, BlobType::Handshake).is_err(), "version");
        let mut v = blob.clone();
        v.push(0);
        assert!(decode(&v, BlobType::Handshake).is_err(), "trailing");
        assert!(decode(&blob[..blob.len() - 1], BlobType::Handshake).is_err(), "truncated");
        let mut missing = handshake_like();
        missing.remove(8);
        assert!(encode(BlobType::Handshake, &missing).is_err());
        // Non-minimal length: tag 1, length 0xA0 0x00 instead of 0x20.
        let bad = [0x02, 0x03, 0x01, 0xA0, 0x00];
        assert!(decode(&bad, BlobType::Handshake).is_err());
    }
}
