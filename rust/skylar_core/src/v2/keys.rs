//! Device keys, bundles and one-time prekey batches (FORMATS sections 3, 7
//! D10–D11; DESIGN section 5).
//!
//! Draw order (reproduces the reference vectors):
//! - X25519 pair: private (32).
//! - ML-KEM pair: d (32), z (32).
//! - Identity: X25519 pair, then ML-DSA seed (32).
//! - Sealed-sender keys: X25519 pair, then ML-KEM pair.
//! - Batch: one pair per key in order.

use zeroize::Zeroizing;

use super::encoding::{arr32, be32, be64, decode, encode, read_be32, read_be64, BlobType, Fields};
use super::kdf::{
    d10_bundle_signed_bytes, d11_batch_signed_bytes, d11_leaf, d11_path, d11_root, d11_verify, CTX_BUNDLE,
    CTX_PREKEY_BATCH,
};
use crate::error::{Error, Result};
use crate::pq::{self, MLDSA_PK_SIZE, MLDSA_SIG_SIZE, MLKEM_EK_SIZE};
use crate::primitives::x25519_public;
use crate::rng::{draw32, Random};

pub const KIND_X25519: u8 = 0x01;
pub const KIND_MLKEM768: u8 = 0x02;

/// Long-term identity: X25519 identity key and ML-DSA-65 signing key.
#[derive(Clone)]
pub struct Identity {
    pub identity_private: Zeroizing<[u8; 32]>,
    pub identity_public: [u8; 32],
    pub signing_public: Vec<u8>,
    pub signing_private: Zeroizing<Vec<u8>>,
}

#[derive(Clone)]
pub struct SignedPrekey {
    pub id: u32,
    pub public: [u8; 32],
    pub private: Zeroizing<[u8; 32]>,
    pub created: u64,
    pub expires: u64,
}

#[derive(Clone)]
pub struct LastResortPqPrekey {
    pub id: u32,
    pub public: Vec<u8>,
    pub private: Zeroizing<Vec<u8>>,
    pub created: u64,
    pub expires: u64,
}

#[derive(Clone)]
pub struct SealedSenderKeys {
    pub id: u32,
    pub x25519_public: [u8; 32],
    pub x25519_private: Zeroizing<[u8; 32]>,
    pub kem_public: Vec<u8>,
    pub kem_private: Zeroizing<Vec<u8>>,
    pub expires: u64,
}

#[derive(Clone)]
pub struct OneTimeKey {
    pub key_id: u32,
    pub public: Vec<u8>,
    pub private: Zeroizing<Vec<u8>>,
}

pub(crate) fn x25519_pair(rng: &mut dyn Random) -> Result<([u8; 32], Zeroizing<[u8; 32]>)> {
    let private = draw32(rng)?;
    Ok((x25519_public(&private), private))
}

pub(crate) fn mlkem_pair(rng: &mut dyn Random) -> Result<(Vec<u8>, Zeroizing<Vec<u8>>)> {
    let d = draw32(rng)?;
    let z = draw32(rng)?;
    Ok(pq::mlkem_keygen(&d, &z))
}

impl Identity {
    pub fn generate(rng: &mut dyn Random) -> Result<Identity> {
        let (identity_public, identity_private) = x25519_pair(rng)?;
        let seed = draw32(rng)?;
        let (signing_public, signing_private) = pq::mldsa_keygen(&seed);
        Ok(Identity { identity_private, identity_public, signing_public, signing_private })
    }
}

impl SignedPrekey {
    pub fn generate(id: u32, created: u64, expires: u64, rng: &mut dyn Random) -> Result<SignedPrekey> {
        let (public, private) = x25519_pair(rng)?;
        Ok(SignedPrekey { id, public, private, created, expires })
    }
}

impl LastResortPqPrekey {
    pub fn generate(id: u32, created: u64, expires: u64, rng: &mut dyn Random) -> Result<LastResortPqPrekey> {
        let (public, private) = mlkem_pair(rng)?;
        Ok(LastResortPqPrekey { id, public, private, created, expires })
    }
}

impl SealedSenderKeys {
    pub fn generate(id: u32, expires: u64, rng: &mut dyn Random) -> Result<SealedSenderKeys> {
        let (x25519_public, x25519_private) = x25519_pair(rng)?;
        let (kem_public, kem_private) = mlkem_pair(rng)?;
        Ok(SealedSenderKeys { id, x25519_public, x25519_private, kem_public, kem_private, expires })
    }
}

/// Everything a bundle states (fields 1–7).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct BundleContent {
    pub user: Vec<u8>,
    pub device: Vec<u8>,
    pub identity_key: [u8; 32],
    pub signing_key: Vec<u8>,
    pub spk_id: u32,
    pub spk: [u8; 32],
    pub spk_created: u64,
    pub spk_expires: u64,
    pub pq_id: u32,
    pub pq: Vec<u8>,
    pub pq_created: u64,
    pub pq_expires: u64,
    pub sealed_id: u32,
    pub sealed_x25519: [u8; 32],
    pub sealed_kem: Vec<u8>,
    pub sealed_expires: u64,
}

impl BundleContent {
    pub fn of(
        user: &[u8],
        device: &[u8],
        id: &Identity,
        spk: &SignedPrekey,
        pq: &LastResortPqPrekey,
        sealed: &SealedSenderKeys,
    ) -> BundleContent {
        BundleContent {
            user: user.to_vec(),
            device: device.to_vec(),
            identity_key: id.identity_public,
            signing_key: id.signing_public.clone(),
            spk_id: spk.id,
            spk: spk.public,
            spk_created: spk.created,
            spk_expires: spk.expires,
            pq_id: pq.id,
            pq: pq.public.clone(),
            pq_created: pq.created,
            pq_expires: pq.expires,
            sealed_id: sealed.id,
            sealed_x25519: sealed.x25519_public,
            sealed_kem: sealed.kem_public.clone(),
            sealed_expires: sealed.expires,
        }
    }

    /// Bundle fields 1–7.
    pub fn fields(&self) -> Fields {
        let mut f = Fields::new();
        f.set(1, self.user.clone());
        f.set(2, self.device.clone());
        f.set(3, self.identity_key);
        f.set(4, self.signing_key.clone());
        f.set(5, [&be32(self.spk_id)[..], &self.spk, &be64(self.spk_created), &be64(self.spk_expires)].concat());
        f.set(6, [&be32(self.pq_id)[..], &self.pq, &be64(self.pq_created), &be64(self.pq_expires)].concat());
        f.set(
            7,
            [&be32(self.sealed_id)[..], &self.sealed_x25519, &self.sealed_kem, &be64(self.sealed_expires)].concat(),
        );
        f
    }

    pub fn from_fields(f: &Fields) -> Result<BundleContent> {
        let f5 = f.req(5)?;
        let f6 = f.req(6)?;
        let f7 = f.req(7)?;
        Ok(BundleContent {
            user: f.req(1)?.to_vec(),
            device: f.req(2)?.to_vec(),
            identity_key: arr32(f.req(3)?)?,
            signing_key: f.req(4)?.to_vec(),
            spk_id: read_be32(f5)?,
            spk: arr32(&f5[4..36])?,
            spk_created: read_be64(&f5[36..])?,
            spk_expires: read_be64(&f5[44..])?,
            pq_id: read_be32(f6)?,
            pq: f6[4..4 + MLKEM_EK_SIZE].to_vec(),
            pq_created: read_be64(&f6[1188..])?,
            pq_expires: read_be64(&f6[1196..])?,
            sealed_id: read_be32(f7)?,
            sealed_x25519: arr32(&f7[4..36])?,
            sealed_kem: f7[36..36 + MLKEM_EK_SIZE].to_vec(),
            sealed_expires: read_be64(&f7[1220..])?,
        })
    }
}

/// Signs a bundle with the device's ML-DSA key (D10).
pub fn sign_bundle(content: &BundleContent, signing_private: &[u8], rnd: &[u8; 32]) -> Result<Vec<u8>> {
    let mut f = content.fields();
    let sig = pq::mldsa_sign(signing_private, CTX_BUNDLE, &d10_bundle_signed_bytes(&f)?, rnd)?;
    f.set(8, sig);
    encode(BlobType::Bundle, &f)
}

/// A bundle that passed [`verify_bundle`].
#[derive(Clone, Debug)]
pub struct VerifiedBundle {
    pub content: BundleContent,
    /// No signing key was pinned yet for this device: pin `content.signing_key`.
    pub first_use: bool,
}

/// Checks a fetched bundle: it decodes, names the expected user and device,
/// carries a valid signature, matches the pinned signing key (if any) and has
/// not expired. The signature is checked before the pin, so a corrupted
/// bundle is "bad signature", not the scarier "signing key changed".
pub fn verify_bundle(
    blob: &[u8],
    expected_user: &[u8],
    expected_device: &[u8],
    pinned_signing_key: Option<&[u8]>,
    now: u64,
) -> Result<VerifiedBundle> {
    let f = decode(blob, BlobType::Bundle)?;
    let content = BundleContent::from_fields(&f)?;
    if content.user != expected_user || content.device != expected_device {
        return Err(Error::WrongIdentity);
    }
    let signed = f.range(1, 7);
    pq::mldsa_verify(&content.signing_key, CTX_BUNDLE, &d10_bundle_signed_bytes(&signed)?, f.req(8)?)?;
    if let Some(pinned) = pinned_signing_key {
        if pinned != content.signing_key.as_slice() {
            return Err(Error::SigningKeyChanged);
        }
    }
    if content.spk_expires <= now || content.pq_expires <= now || content.sealed_expires <= now {
        return Err(Error::Expired);
    }
    if !pq::mlkem_ek_valid(&content.pq) || !pq::mlkem_ek_valid(&content.sealed_kem) {
        return Err(Error::Malformed);
    }
    Ok(VerifiedBundle { content, first_use: pinned_signing_key.is_none() })
}

/// One one-time key as the directory serves it: the key plus what proves it
/// belongs to a batch the device signed.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ServedKey {
    pub batch_id: u32,
    pub kind: u8,
    pub count: u16,
    pub root: [u8; 32],
    pub signature: Vec<u8>,
    pub index: u16,
    pub key_id: u32,
    pub key: Vec<u8>,
    /// Sibling hashes bottom-up, 32 bytes each.
    pub path: Vec<u8>,
}

/// A freshly made batch: private keys for the device, the upload blob and
/// one served record per key for the directory.
pub struct Batch {
    pub batch_id: u32,
    pub kind: u8,
    pub keys: Vec<OneTimeKey>,
    pub root: [u8; 32],
    pub signature: Vec<u8>,
    pub records: Vec<ServedKey>,
}

impl Batch {
    /// The PrekeyBatch blob (0x02) uploaded to the directory.
    pub fn upload_blob(&self) -> Result<Vec<u8>> {
        let mut keys = Vec::new();
        for k in &self.keys {
            keys.extend_from_slice(&be32(k.key_id));
            keys.extend_from_slice(&k.public);
        }
        let mut f = Fields::new();
        f.set(1, be32(self.batch_id));
        f.set(2, [self.kind]);
        f.set(3, (self.keys.len() as u16).to_be_bytes());
        f.set(4, keys);
        f.set(5, self.root);
        f.set(6, self.signature.clone());
        encode(BlobType::PrekeyBatch, &f)
    }
}

/// Makes `count` one-time keys of `kind` and signs their Merkle root once
/// (DESIGN decision D4).
pub fn new_batch(
    kind: u8,
    batch_id: u32,
    first_key_id: u32,
    count: u16,
    signing_private: &[u8],
    rng: &mut dyn Random,
    rnd: &[u8; 32],
) -> Result<Batch> {
    if (kind != KIND_X25519 && kind != KIND_MLKEM768) || count == 0 || count > 1000 {
        return Err(Error::InvalidLength);
    }
    let mut keys = Vec::with_capacity(count as usize);
    let mut leaves = Vec::with_capacity(count as usize);
    for i in 0..count as u32 {
        let key_id = first_key_id.wrapping_add(i);
        let (public, private) = if kind == KIND_X25519 {
            let (p, s) = x25519_pair(rng)?;
            (p.to_vec(), Zeroizing::new(s.to_vec()))
        } else {
            mlkem_pair(rng)?
        };
        leaves.push(d11_leaf(kind, key_id, &public));
        keys.push(OneTimeKey { key_id, public, private });
    }
    let root = d11_root(&leaves);
    let signature = pq::mldsa_sign(
        signing_private,
        CTX_PREKEY_BATCH,
        &d11_batch_signed_bytes(batch_id, kind, count, &root),
        rnd,
    )?;
    let records = keys
        .iter()
        .enumerate()
        .map(|(i, k)| ServedKey {
            batch_id,
            kind,
            count,
            root,
            signature: signature.clone(),
            index: i as u16,
            key_id: k.key_id,
            key: k.public.clone(),
            path: d11_path(&leaves, i).concat(),
        })
        .collect();
    Ok(Batch { batch_id, kind, keys, root, signature, records })
}

/// Checks a served one-time key against the owner's signing key.
pub fn verify_served_key(k: &ServedKey, expected_kind: u8, signing_public: &[u8]) -> Result<()> {
    if k.kind != KIND_X25519 && k.kind != KIND_MLKEM768 {
        return Err(Error::Malformed);
    }
    if k.kind != expected_kind {
        return Err(Error::Malformed);
    }
    let key_size = if k.kind == KIND_X25519 { 32 } else { MLKEM_EK_SIZE };
    if k.key.len() != key_size
        || k.signature.len() != MLDSA_SIG_SIZE
        || k.count == 0
        || k.index >= k.count
        || !k.path.len().is_multiple_of(32)
        || k.path.len() > 32 * 16
        || signing_public.len() != MLDSA_PK_SIZE
    {
        return Err(Error::Malformed);
    }
    if k.kind == KIND_MLKEM768 && !pq::mlkem_ek_valid(&k.key) {
        return Err(Error::Malformed);
    }
    let path: Vec<[u8; 32]> = k.path.chunks(32).map(arr32).collect::<Result<_>>()?;
    let leaf = d11_leaf(k.kind, k.key_id, &k.key);
    if !d11_verify(&leaf, k.index as usize, k.count as usize, &path, &k.root) {
        return Err(Error::BadPath);
    }
    pq::mldsa_verify(
        signing_public,
        CTX_PREKEY_BATCH,
        &d11_batch_signed_bytes(k.batch_id, k.kind, k.count, &k.root),
        &k.signature,
    )
}
