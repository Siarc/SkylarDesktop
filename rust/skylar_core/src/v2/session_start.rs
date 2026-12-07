//! Session start: PQXDH v2 with the initiator's ML-DSA signature (DESIGN
//! section 6, FORMATS D1–D3, D9).
//!
//! Initiator draw order: EK (32), KEM m (32), PQ ratchet key d (32) z (32),
//! signature rnd (32).

use zeroize::Zeroizing;

use super::encoding::{arr32, be32, decode, encode, read_be32, BlobType, Fields};
use super::kdf::{d1_session_secret, d2_session_ad, d3_first_root, d9_handshake_signed_bytes, CTX_HANDSHAKE};
use super::keys::{mlkem_pair, BundleContent, Identity, ServedKey};
use crate::error::{Error, Result};
use crate::pq::{self, MLDSA_PK_SIZE};
use crate::primitives::{sha256, x25519, x25519_public};
use crate::rng::{draw32, Random};

pub const PQ_ONE_TIME: u8 = 0x01;
pub const PQ_LAST_RESORT: u8 = 0x02;

/// What the initiator gets from [`initiate`].
pub struct Initiation {
    /// Handshake blob (0x03), attached to every message until the peer replies.
    pub handshake: Vec<u8>,
    pub handshake_id: [u8; 32],
    pub session_ad: Vec<u8>,
    pub root_key: Zeroizing<[u8; 32]>,
    /// The initiator's first post-quantum ratchet key pair.
    pub pq_ratchet_public: Vec<u8>,
    pub pq_ratchet_private: Zeroizing<Vec<u8>>,
    /// The responder's signed prekey: the initiator's first peer ratchet key.
    pub peer_spk: [u8; 32],
}

/// Starts a session with the device whose verified bundle is `bundle`.
/// `one_time_x25519` and `one_time_mlkem` are served keys the caller has
/// already checked with `verify_served_key` against that bundle's signing key.
pub fn initiate(
    self_id: &Identity,
    self_user: &[u8],
    self_device: &[u8],
    bundle: &BundleContent,
    one_time_x25519: Option<&ServedKey>,
    one_time_mlkem: Option<&ServedKey>,
    rng: &mut dyn Random,
) -> Result<Initiation> {
    let ek_private = draw32(rng)?;
    let ek_public = x25519_public(&ek_private);

    let (pq_key, pq_kind, pq_id) = match one_time_mlkem {
        Some(k) => (k.key.as_slice(), PQ_ONE_TIME, k.key_id),
        None => (bundle.pq.as_slice(), PQ_LAST_RESORT, bundle.pq_id),
    };
    let m = draw32(rng)?;
    let (ss, ct) = pq::mlkem_encaps(pq_key, &m)?;

    let dh1 = x25519(&self_id.identity_private, &bundle.spk);
    let dh2 = x25519(&ek_private, &bundle.identity_key);
    let dh3 = x25519(&ek_private, &bundle.spk);
    let dh4 = match one_time_x25519 {
        Some(k) => Some(x25519(&ek_private, &arr32(&k.key)?)),
        None => None,
    };
    let mut dhs: Vec<&[u8; 32]> = vec![&dh1, &dh2, &dh3];
    if let Some(d) = &dh4 {
        dhs.push(d);
    }
    let sk = d1_session_secret(&dhs, &ss)?;
    let session_ad = d2_session_ad(
        &self_id.identity_public,
        &bundle.identity_key,
        &self_id.signing_public,
        &bundle.signing_key,
        self_user,
        self_device,
        &bundle.user,
        &bundle.device,
    );
    let (pq_ratchet_public, pq_ratchet_private) = mlkem_pair(rng)?;

    let mut hs = Fields::new();
    hs.set(1, self_id.identity_public);
    hs.set(2, ek_public);
    hs.set(3, ct);
    hs.set(4, be32(bundle.spk_id));
    hs.set(5, [&[pq_kind][..], &be32(pq_id)].concat());
    if let Some(k) = one_time_x25519 {
        hs.set(6, be32(k.key_id));
    }
    hs.set(7, pq_ratchet_public.clone());
    let signed = d9_handshake_signed_bytes(&session_ad, &bundle.fields(), &hs)?;
    let rnd = draw32(rng)?;
    hs.set(8, pq::mldsa_sign(&self_id.signing_private, CTX_HANDSHAKE, &signed, &rnd)?);

    Ok(Initiation {
        handshake: encode(BlobType::Handshake, &hs)?,
        handshake_id: sha256(&ek_public),
        session_ad,
        root_key: d3_first_root(&sk)?,
        pq_ratchet_public,
        pq_ratchet_private,
        peer_spk: bundle.spk,
    })
}

/// The handshake id (SHA-256 of the ephemeral key), for replay refusal.
pub fn handshake_id(handshake: &[u8]) -> Result<[u8; 32]> {
    Ok(sha256(decode(handshake, BlobType::Handshake)?.req(2)?))
}

/// The responder's view of the initiator, from the initiator's verified
/// bundle.
pub struct Peer<'a> {
    pub identity_key: &'a [u8; 32],
    pub signing_key: &'a [u8],
    pub user: &'a [u8],
    pub device: &'a [u8],
}

/// The responder's private prekeys, looked up by the ids a handshake names.
pub trait OwnKeys {
    /// The bundle (signed blob) this device published with signed prekey `spk_id`.
    fn bundle(&self, spk_id: u32) -> Option<Vec<u8>>;
    fn signed_prekey(&self, spk_id: u32) -> Option<(Zeroizing<[u8; 32]>, [u8; 32])>;
    fn last_resort_private(&self, id: u32) -> Option<Zeroizing<Vec<u8>>>;
    fn one_time_mlkem_private(&self, id: u32) -> Option<Zeroizing<Vec<u8>>>;
    fn one_time_x25519_private(&self, id: u32) -> Option<Zeroizing<[u8; 32]>>;
}

/// What the responder gets from [`respond`].
pub struct Response {
    pub handshake_id: [u8; 32],
    pub session_ad: Vec<u8>,
    pub root_key: Zeroizing<[u8; 32]>,
    pub peer_pq_ratchet_key: Vec<u8>,
    /// The signed prekey pair: the responder's first own ratchet key.
    pub spk_private: Zeroizing<[u8; 32]>,
    pub spk_public: [u8; 32],
    pub used_one_time_x25519: Option<u32>,
    pub used_one_time_mlkem: Option<u32>,
}

/// Accepts a handshake. Nothing secret is touched before the signature shows
/// the handshake comes from `initiator`, for this device, for the bundle the
/// initiator used.
pub fn respond(
    self_id: &Identity,
    self_user: &[u8],
    self_device: &[u8],
    initiator: &Peer<'_>,
    handshake: &[u8],
    keys: &dyn OwnKeys,
) -> Result<Response> {
    let hs = decode(handshake, BlobType::Handshake)?;
    if hs.req(1)? != initiator.identity_key.as_slice() {
        return Err(Error::WrongInitiator);
    }
    if initiator.signing_key.len() != MLDSA_PK_SIZE {
        return Err(Error::BadSignature);
    }
    let spk_id = read_be32(hs.req(4)?)?;
    let bundle = keys.bundle(spk_id).ok_or(Error::UnknownPrekey)?;
    let bundle_fields = decode(&bundle, BlobType::Bundle).map_err(|_| Error::UnknownPrekey)?;
    let session_ad = d2_session_ad(
        initiator.identity_key,
        &self_id.identity_public,
        initiator.signing_key,
        &self_id.signing_public,
        initiator.user,
        initiator.device,
        self_user,
        self_device,
    );
    let signed = d9_handshake_signed_bytes(&session_ad, &bundle_fields.range(1, 7), &hs.range(1, 7))?;
    pq::mldsa_verify(initiator.signing_key, CTX_HANDSHAKE, &signed, hs.req(8)?)?;

    let (spk_private, spk_public) = keys.signed_prekey(spk_id).ok_or(Error::UnknownPrekey)?;
    let pq_ref = hs.req(5)?;
    let pq_kind = pq_ref[0];
    let pq_id = read_be32(&pq_ref[1..])?;
    let pq_private = match pq_kind {
        PQ_ONE_TIME => keys.one_time_mlkem_private(pq_id),
        PQ_LAST_RESORT => keys.last_resort_private(pq_id),
        _ => return Err(Error::Malformed),
    }
    .ok_or(Error::UnknownPrekey)?;
    let opk_id = match hs.get(6) {
        Some(b) => Some(read_be32(b)?),
        None => None,
    };
    let opk_private = match opk_id {
        Some(id) => Some(keys.one_time_x25519_private(id).ok_or(Error::UnknownPrekey)?),
        None => None,
    };
    let peer_pq_ratchet_key = hs.req(7)?.to_vec();
    if !pq::mlkem_ek_valid(&peer_pq_ratchet_key) {
        return Err(Error::Malformed);
    }

    let ss = pq::mlkem_decaps(&pq_private, hs.req(3)?)?;
    let ik_a = arr32(hs.req(1)?)?;
    let ek_a = arr32(hs.req(2)?)?;
    let dh1 = x25519(&spk_private, &ik_a);
    let dh2 = x25519(&self_id.identity_private, &ek_a);
    let dh3 = x25519(&spk_private, &ek_a);
    let dh4 = opk_private.as_ref().map(|k| x25519(k, &ek_a));
    let mut dhs: Vec<&[u8; 32]> = vec![&dh1, &dh2, &dh3];
    if let Some(d) = &dh4 {
        dhs.push(d);
    }
    let sk = d1_session_secret(&dhs, &ss)?;

    Ok(Response {
        handshake_id: sha256(&ek_a),
        session_ad,
        root_key: d3_first_root(&sk)?,
        peer_pq_ratchet_key,
        spk_private,
        spk_public,
        used_one_time_x25519: opk_id,
        used_one_time_mlkem: (pq_kind == PQ_ONE_TIME).then_some(pq_id),
    })
}
