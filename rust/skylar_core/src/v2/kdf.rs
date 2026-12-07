//! Derivations D1–D11 (MESSAGE_CRYPTO_V2_FORMATS section 7).

use zeroize::Zeroizing;

use super::encoding::{be16_lp, encode_partial, BlobType, Fields};
use crate::error::{Error, Result};
use crate::primitives::{hkdf_sha256, hmac_sha256, sha256};

pub const Z32: [u8; 32] = [0u8; 32];
const F32: [u8; 32] = [0xFFu8; 32];

pub const LABEL_SK: &[u8] = b"Skylar_PQXDH_v2_X25519_SHA-256_ML-KEM-768";
pub const LABEL_RATCHET: &[u8] = b"Skylar_Ratchet_v2";
pub const LABEL_RATCHET_PQ: &[u8] = b"Skylar_Ratchet_v2_PQ";
pub const LABEL_INIT: &[u8] = b"Skylar_Init_v2";
pub const LABEL_MK: &[u8] = b"Skylar_MK_v2";

pub const CTX_BUNDLE: &[u8] = b"skylar-bundle-v2";
pub const CTX_PREKEY_BATCH: &[u8] = b"skylar-prekey-batch-v2";
pub const CTX_HANDSHAKE: &[u8] = b"skylar-handshake-v2";

/// Two derived 32-byte keys (root and chain, or message and chain).
pub type KeyPair32 = (Zeroizing<[u8; 32]>, Zeroizing<[u8; 32]>);

/// D1: session secret from the X25519 results and the ML-KEM secret. Any
/// all-zero DH aborts.
pub fn d1_session_secret(dhs: &[&[u8; 32]], ss_kem: &[u8; 32]) -> Result<Zeroizing<[u8; 32]>> {
    let mut ikm = Zeroizing::new(Vec::with_capacity(32 * (dhs.len() + 2)));
    ikm.extend_from_slice(&F32);
    for dh in dhs {
        if **dh == Z32 {
            return Err(Error::ZeroDh);
        }
        ikm.extend_from_slice(*dh);
    }
    ikm.extend_from_slice(ss_kem);
    let mut sk = Zeroizing::new([0u8; 32]);
    hkdf_sha256(&Z32, &ikm, LABEL_SK, sk.as_mut())?;
    Ok(sk)
}

/// D2: session associated data (A = initiator).
#[allow(clippy::too_many_arguments)]
pub fn d2_session_ad(
    ik_a: &[u8],
    ik_b: &[u8],
    sig_a: &[u8],
    sig_b: &[u8],
    user_a: &[u8],
    dev_a: &[u8],
    user_b: &[u8],
    dev_b: &[u8],
) -> Vec<u8> {
    let mut ad = b"SkylarAD2".to_vec();
    for part in [ik_a, ik_b, &sha256(sig_a), &sha256(sig_b), user_a, dev_a, user_b, dev_b] {
        be16_lp(&mut ad, part);
    }
    ad
}

/// D3: first root key.
pub fn d3_first_root(sk: &[u8; 32]) -> Result<Zeroizing<[u8; 32]>> {
    let mut rk = Zeroizing::new([0u8; 32]);
    hkdf_sha256(&Z32, sk, LABEL_INIT, rk.as_mut())?;
    Ok(rk)
}

/// D4: root step, optionally mixing in a post-quantum secret. Returns
/// `(new root key, chain key)`.
pub fn d4_root_step(
    rk: &[u8; 32],
    dh: &[u8; 32],
    ss_pq: Option<&[u8; 32]>,
) -> Result<KeyPair32> {
    if *dh == Z32 {
        return Err(Error::ZeroDh);
    }
    let mut out = Zeroizing::new([0u8; 64]);
    match ss_pq {
        Some(ss) => {
            let mut ikm = Zeroizing::new([0u8; 64]);
            ikm[..32].copy_from_slice(dh);
            ikm[32..].copy_from_slice(ss);
            hkdf_sha256(rk, ikm.as_ref(), LABEL_RATCHET_PQ, out.as_mut())?;
        }
        None => hkdf_sha256(rk, dh, LABEL_RATCHET, out.as_mut())?,
    }
    Ok(split32(&out))
}

/// D5: chain step. Returns `(message key, next chain key)`.
pub fn d5_chain_step(ck: &[u8; 32]) -> KeyPair32 {
    (
        Zeroizing::new(hmac_sha256(ck, &[0x01])),
        Zeroizing::new(hmac_sha256(ck, &[0x02])),
    )
}

/// D6: AES key and nonce from a message key.
pub fn d6_message_key(mk: &[u8; 32]) -> Result<(Zeroizing<[u8; 32]>, [u8; 12])> {
    let mut out = Zeroizing::new([0u8; 44]);
    hkdf_sha256(&Z32, mk, LABEL_MK, out.as_mut())?;
    let mut key = Zeroizing::new([0u8; 32]);
    key.copy_from_slice(&out[..32]);
    let mut nonce = [0u8; 12];
    nonce.copy_from_slice(&out[32..]);
    Ok((key, nonce))
}

/// D7: message AD = session AD ‖ the encoded header fields 1–4.
pub fn d7_message_ad(session_ad: &[u8], header: &Fields) -> Result<Vec<u8>> {
    let mut ad = session_ad.to_vec();
    ad.extend_from_slice(&encode_partial(BlobType::RatchetMessage, header)?);
    Ok(ad)
}

/// D8: post-quantum key id.
pub fn d8_pq_key_id(ek: &[u8]) -> [u8; 8] {
    let h = sha256(ek);
    let mut id = [0u8; 8];
    id.copy_from_slice(&h[..8]);
    id
}

/// D9: bytes the initiator signs: session AD ‖ SHA-256(bundle fields 1–7) ‖
/// handshake fields 1–7.
pub fn d9_handshake_signed_bytes(session_ad: &[u8], bundle_1_7: &Fields, handshake_1_7: &Fields) -> Result<Vec<u8>> {
    let mut out = session_ad.to_vec();
    out.extend_from_slice(&sha256(&encode_partial(BlobType::Bundle, bundle_1_7)?));
    out.extend_from_slice(&encode_partial(BlobType::Handshake, handshake_1_7)?);
    Ok(out)
}

/// D10: bytes a bundle signature covers.
pub fn d10_bundle_signed_bytes(bundle_1_7: &Fields) -> Result<Vec<u8>> {
    encode_partial(BlobType::Bundle, bundle_1_7)
}

/// D11: Merkle tree over a prekey batch.
pub fn d11_leaf(kind: u8, key_id: u32, key: &[u8]) -> [u8; 32] {
    let mut b = vec![0x00, kind];
    b.extend_from_slice(&key_id.to_be_bytes());
    b.extend_from_slice(key);
    sha256(&b)
}

pub fn d11_node(left: &[u8; 32], right: &[u8; 32]) -> [u8; 32] {
    let mut b = [0u8; 65];
    b[0] = 0x01;
    b[1..33].copy_from_slice(left);
    b[33..].copy_from_slice(right);
    sha256(&b)
}

fn d11_levels(leaves: &[[u8; 32]]) -> Vec<Vec<[u8; 32]>> {
    let mut levels = vec![leaves.to_vec()];
    while levels.last().map_or(0, Vec::len) > 1 {
        let cur = levels.last().expect("non-empty");
        let next = cur
            .chunks(2)
            .map(|p| if p.len() == 2 { d11_node(&p[0], &p[1]) } else { p[0] })
            .collect();
        levels.push(next);
    }
    levels
}

pub fn d11_root(leaves: &[[u8; 32]]) -> [u8; 32] {
    d11_levels(leaves).last().and_then(|l| l.first().copied()).unwrap_or(Z32)
}

/// Sibling hashes bottom-up; a level with no sibling contributes nothing.
pub fn d11_path(leaves: &[[u8; 32]], index: usize) -> Vec<[u8; 32]> {
    let levels = d11_levels(leaves);
    let mut path = Vec::new();
    let mut i = index;
    for level in &levels[..levels.len() - 1] {
        let sib = i ^ 1;
        if sib < level.len() {
            path.push(level[sib]);
        }
        i /= 2;
    }
    path
}

pub fn d11_verify(leaf: &[u8; 32], index: usize, count: usize, path: &[[u8; 32]], root: &[u8; 32]) -> bool {
    if index >= count {
        return false;
    }
    let (mut h, mut i, mut n, mut p) = (*leaf, index, count, 0usize);
    while n > 1 {
        let sib = i ^ 1;
        if sib < n {
            let Some(s) = path.get(p) else { return false };
            h = if i & 1 == 1 { d11_node(s, &h) } else { d11_node(&h, s) };
            p += 1;
        }
        i /= 2;
        n = n.div_ceil(2);
    }
    p == path.len() && h == *root
}

pub fn d11_batch_signed_bytes(batch_id: u32, kind: u8, count: u16, root: &[u8; 32]) -> Vec<u8> {
    let mut b = batch_id.to_be_bytes().to_vec();
    b.push(kind);
    b.extend_from_slice(&count.to_be_bytes());
    b.extend_from_slice(root);
    b
}

fn split32(out: &[u8; 64]) -> KeyPair32 {
    let mut a = Zeroizing::new([0u8; 32]);
    let mut b = Zeroizing::new([0u8; 32]);
    a.copy_from_slice(&out[..32]);
    b.copy_from_slice(&out[32..]);
    (a, b)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn merkle_paths_verify_for_every_size() {
        for count in 1..=17usize {
            let leaves: Vec<[u8; 32]> = (0..count).map(|i| d11_leaf(1, i as u32, &[i as u8; 32])).collect();
            let root = d11_root(&leaves);
            for i in 0..count {
                let path = d11_path(&leaves, i);
                assert!(d11_verify(&leaves[i], i, count, &path, &root), "count {count} index {i}");
                let other = d11_leaf(1, 999, &[0; 32]);
                assert!(!d11_verify(&other, i, count, &path, &root));
            }
        }
    }

    #[test]
    fn zero_dh_is_refused() {
        assert_eq!(d4_root_step(&[1; 32], &Z32, None).unwrap_err(), Error::ZeroDh);
        assert_eq!(d1_session_secret(&[&[1; 32], &Z32], &[2; 32]).unwrap_err(), Error::ZeroDh);
    }
}
