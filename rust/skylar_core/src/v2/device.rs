//! The API apps use: a [`Device`] (own keys, bundles, one-time prekeys) and a
//! [`Session`] per peer device (handshake, padding, ratchet).
//!
//! Every method that changes state does all fallible work first and changes
//! `self` only on success, so a refused message or handshake never damages
//! stored state. Apps persist the result of [`Device::encode`] and
//! [`Session::encode`] after each change, before sending or showing anything.

use std::collections::VecDeque;

use zeroize::Zeroizing;

use super::encoding::{arr32, be32, be64, decode, encode, read_be32, read_be64, BlobType, Fields};
use super::keys::{
    new_batch, sign_bundle, verify_served_key, Batch, BundleContent, Identity, LastResortPqPrekey, OneTimeKey,
    SealedSenderKeys, ServedKey, SignedPrekey, KIND_MLKEM768, KIND_X25519,
};
use super::padding::{pad, unpad};
use super::ratchet::RatchetState;
use super::session_start::{handshake_id, initiate, respond, OwnKeys, Peer};
use crate::error::{Error, Result};
use crate::pq::{mlkem_public_of, MLDSA_SK_SIZE, MLKEM_DK_SIZE};
use crate::primitives::x25519_public;
use crate::rng::{draw32, Random};

const DAY: u64 = 86_400;
/// Signed prekey and last-resort PQ prekey: new every 7 days, kept 30.
pub const PREKEY_ROTATION: u64 = 7 * DAY;
pub const PREKEY_LIFETIME: u64 = 30 * DAY;
/// Sealed-sender keys: new every 30 days, old ones kept 30 more.
pub const SEALED_ROTATION: u64 = 30 * DAY;
pub const SEALED_LIFETIME: u64 = 60 * DAY;
pub const MAX_ONE_TIME_KEYS: usize = 2000;
const MAX_PREKEYS: usize = 8;
const MAX_SEALED: usize = 4;
const MAX_SEEN_HANDSHAKES: usize = 4096;

/// This device's keys. Private: store [`Device::encode`] only in protected
/// storage (the OS key store wraps it on each platform).
pub struct Device {
    user: Vec<u8>,
    device: Vec<u8>,
    identity: Identity,
    spks: Vec<SignedPrekey>,
    last_resort: Vec<LastResortPqPrekey>,
    sealed: Vec<SealedSenderKeys>,
    one_time_x25519: Vec<OneTimeKey>,
    one_time_mlkem: Vec<OneTimeKey>,
    next_key_id: u32,
    next_batch_id: u32,
    /// Published bundles a handshake may still name, oldest first.
    bundles: Vec<Vec<u8>>,
    seen_handshakes: VecDeque<[u8; 32]>,
}

impl Device {
    /// Creates a device: identity, first signed prekey, last-resort PQ
    /// prekey, sealed-sender keys and the first bundle.
    ///
    /// Draw order: identity, signed prekey, last-resort key, sealed-sender
    /// keys, bundle signature rnd (32).
    pub fn create(user: &[u8], device: &[u8], now: u64, rng: &mut dyn Random) -> Result<Device> {
        if user.is_empty() || user.len() > 1024 || device.is_empty() || device.len() > 256 {
            return Err(Error::InvalidLength);
        }
        let identity = Identity::generate(rng)?;
        let mut d = Device {
            user: user.to_vec(),
            device: device.to_vec(),
            identity,
            spks: Vec::new(),
            last_resort: Vec::new(),
            sealed: Vec::new(),
            one_time_x25519: Vec::new(),
            one_time_mlkem: Vec::new(),
            next_key_id: 1,
            next_batch_id: 1,
            bundles: Vec::new(),
            seen_handshakes: VecDeque::new(),
        };
        d.add_prekeys(now, rng)?;
        d.add_sealed(now, rng)?;
        d.publish(rng)?;
        Ok(d)
    }

    fn take_key_id(&mut self) -> u32 {
        let id = self.next_key_id;
        self.next_key_id = self.next_key_id.wrapping_add(1).max(1);
        id
    }

    fn add_prekeys(&mut self, now: u64, rng: &mut dyn Random) -> Result<()> {
        let spk_id = self.take_key_id();
        let spk = SignedPrekey::generate(spk_id, now, now + PREKEY_LIFETIME, rng)?;
        let pq_id = self.take_key_id();
        let pq = LastResortPqPrekey::generate(pq_id, now, now + PREKEY_LIFETIME, rng)?;
        self.spks.push(spk);
        self.last_resort.push(pq);
        Ok(())
    }

    fn add_sealed(&mut self, now: u64, rng: &mut dyn Random) -> Result<()> {
        let id = self.take_key_id();
        self.sealed.push(SealedSenderKeys::generate(id, now + SEALED_LIFETIME, rng)?);
        Ok(())
    }

    /// Signs a bundle over the newest keys and keeps it answerable.
    fn publish(&mut self, rng: &mut dyn Random) -> Result<()> {
        let content = BundleContent::of(
            &self.user,
            &self.device,
            &self.identity,
            self.spks.last().ok_or(Error::Malformed)?,
            self.last_resort.last().ok_or(Error::Malformed)?,
            self.sealed.last().ok_or(Error::Malformed)?,
        );
        let rnd = draw32(rng)?;
        let blob = sign_bundle(&content, &self.identity.signing_private, &rnd)?;
        self.bundles.push(blob);
        Ok(())
    }

    /// The newest bundle: upload it to the key directory.
    pub fn bundle(&self) -> &[u8] {
        self.bundles.last().map(Vec::as_slice).unwrap_or_default()
    }

    pub fn user(&self) -> &[u8] {
        &self.user
    }

    pub fn device_id(&self) -> &[u8] {
        &self.device
    }

    pub fn identity_public(&self) -> &[u8; 32] {
        &self.identity.identity_public
    }

    pub fn signing_public(&self) -> &[u8] {
        &self.identity.signing_public
    }

    /// One-time keys still held: `(X25519, ML-KEM)`.
    pub fn one_time_counts(&self) -> (usize, usize) {
        (self.one_time_x25519.len(), self.one_time_mlkem.len())
    }

    /// Rotates prekeys and sealed-sender keys when due and drops expired
    /// ones. Returns `true` when a new bundle must be uploaded.
    pub fn maintain(&mut self, now: u64, rng: &mut dyn Random) -> Result<bool> {
        let prekeys_due = self.spks.last().is_none_or(|k| now >= k.created.saturating_add(PREKEY_ROTATION));
        let sealed_due = self
            .sealed
            .last()
            .is_none_or(|k| now >= k.expires.saturating_sub(SEALED_LIFETIME).saturating_add(SEALED_ROTATION));
        if !prekeys_due && !sealed_due {
            return Ok(false);
        }
        let mut next = self.clone_keys();
        if prekeys_due {
            next.add_prekeys(now, rng)?;
        }
        if sealed_due {
            next.add_sealed(now, rng)?;
        }
        next.publish(rng)?;
        next.expire(now);
        *self = next;
        Ok(true)
    }

    fn expire(&mut self, now: u64) {
        let keep_newest = |len: usize, i: usize| i + 1 == len;
        let n = self.spks.len();
        let mut i = 0;
        self.spks.retain(|k| {
            let keep = k.expires > now || keep_newest(n, i);
            i += 1;
            keep
        });
        let n = self.last_resort.len();
        let mut i = 0;
        self.last_resort.retain(|k| {
            let keep = k.expires > now || keep_newest(n, i);
            i += 1;
            keep
        });
        let n = self.sealed.len();
        let mut i = 0;
        self.sealed.retain(|k| {
            let keep = k.expires > now || keep_newest(n, i);
            i += 1;
            keep
        });
        while self.spks.len() > MAX_PREKEYS {
            self.spks.remove(0);
        }
        while self.last_resort.len() > MAX_PREKEYS {
            self.last_resort.remove(0);
        }
        while self.sealed.len() > MAX_SEALED {
            self.sealed.remove(0);
        }
        let spk_ids: Vec<u32> = self.spks.iter().map(|k| k.id).collect();
        self.bundles.retain(|b| {
            decode(b, BlobType::Bundle)
                .ok()
                .and_then(|f| f.get(5).and_then(|v| read_be32(v).ok()))
                .is_some_and(|id| spk_ids.contains(&id))
        });
    }

    /// Makes a batch of one-time keys of `kind` (`KIND_X25519` or
    /// `KIND_MLKEM768`) and keeps their private halves. Upload the returned
    /// batch's blob and records to the directory.
    ///
    /// Draw order: the batch signature rnd (32), then one pair per key.
    pub fn new_batch(&mut self, kind: u8, count: u16, rng: &mut dyn Random) -> Result<Batch> {
        let held = if kind == KIND_X25519 { self.one_time_x25519.len() } else { self.one_time_mlkem.len() };
        if held + count as usize > MAX_ONE_TIME_KEYS {
            return Err(Error::InvalidLength);
        }
        let first = self.next_key_id;
        let rnd = draw32(rng)?;
        let batch = new_batch(kind, self.next_batch_id, first, count, &self.identity.signing_private, rng, &rnd)?;
        let list = if kind == KIND_X25519 { &mut self.one_time_x25519 } else { &mut self.one_time_mlkem };
        list.extend(batch.keys.iter().cloned());
        self.next_key_id = first.wrapping_add(count as u32).max(1);
        self.next_batch_id = self.next_batch_id.wrapping_add(1).max(1);
        Ok(batch)
    }

    /// `true` when this device has already accepted `handshake` (a later
    /// [`Device::accept`] of it would be refused as a replay).
    pub fn has_seen_handshake(&self, handshake: &[u8]) -> bool {
        handshake_id(handshake).is_ok_and(|id| self.seen_handshakes.contains(&id))
    }

    fn clone_keys(&self) -> Device {
        Device {
            user: self.user.clone(),
            device: self.device.clone(),
            identity: self.identity.clone(),
            spks: self.spks.clone(),
            last_resort: self.last_resort.clone(),
            sealed: self.sealed.clone(),
            one_time_x25519: self.one_time_x25519.clone(),
            one_time_mlkem: self.one_time_mlkem.clone(),
            next_key_id: self.next_key_id,
            next_batch_id: self.next_batch_id,
            bundles: self.bundles.clone(),
            seen_handshakes: self.seen_handshakes.clone(),
        }
    }

    /// Accepts a peer's first message. `initiator` is the initiator's bundle
    /// content, verified with `verify_bundle` (and pinned) by the caller.
    /// Consumes the one-time keys the handshake used.
    pub fn accept(
        &mut self,
        initiator: &BundleContent,
        handshake: &[u8],
        first_message: &[u8],
        now: u64,
        rng: &mut dyn Random,
    ) -> Result<(Session, Zeroizing<Vec<u8>>)> {
        let id = handshake_id(handshake)?;
        if self.seen_handshakes.contains(&id) {
            return Err(Error::Replay);
        }
        let peer = Peer {
            identity_key: &initiator.identity_key,
            signing_key: &initiator.signing_key,
            user: &initiator.user,
            device: &initiator.device,
        };
        let r = respond(&self.identity, &self.user, &self.device, &peer, handshake, self)?;
        let state = RatchetState::init_responder(
            &r.root_key,
            r.session_ad.clone(),
            r.peer_pq_ratchet_key.clone(),
            r.spk_private.clone(),
            r.spk_public,
            now,
        );
        let mut session = Session { state, pending_handshake: None };
        let plaintext = session.decrypt(first_message, now, rng)?;

        // Success: only now consume one-time keys and remember the handshake.
        if let Some(k) = r.used_one_time_x25519 {
            self.one_time_x25519.retain(|o| o.key_id != k);
        }
        if let Some(k) = r.used_one_time_mlkem {
            self.one_time_mlkem.retain(|o| o.key_id != k);
        }
        self.seen_handshakes.push_back(r.handshake_id);
        while self.seen_handshakes.len() > MAX_SEEN_HANDSHAKES {
            self.seen_handshakes.pop_front();
        }
        Ok((session, plaintext))
    }

    /// DeviceKeys blob (0x0D). Secret: keep it in protected storage.
    pub fn encode(&self) -> Result<Zeroizing<Vec<u8>>> {
        let mut f = Fields::new();
        f.set(1, self.user.clone());
        f.set(2, self.device.clone());
        f.set(3, *self.identity.identity_private);
        f.set(4, self.identity.signing_private.to_vec());
        let mut b = Zeroizing::new(Vec::new());
        for k in &self.spks {
            b.extend_from_slice(&be32(k.id));
            b.extend_from_slice(k.private.as_ref());
            b.extend_from_slice(&be64(k.created));
            b.extend_from_slice(&be64(k.expires));
        }
        f.set(5, b.to_vec());
        let mut b = Zeroizing::new(Vec::new());
        for k in &self.last_resort {
            b.extend_from_slice(&be32(k.id));
            b.extend_from_slice(&k.private);
            b.extend_from_slice(&be64(k.created));
            b.extend_from_slice(&be64(k.expires));
        }
        f.set(6, b.to_vec());
        let mut b = Zeroizing::new(Vec::new());
        for k in &self.sealed {
            b.extend_from_slice(&be32(k.id));
            b.extend_from_slice(k.x25519_private.as_ref());
            b.extend_from_slice(&k.kem_private);
            b.extend_from_slice(&be64(k.expires));
        }
        f.set(7, b.to_vec());
        if !self.one_time_x25519.is_empty() {
            let mut b = Zeroizing::new(Vec::new());
            for k in &self.one_time_x25519 {
                b.extend_from_slice(&be32(k.key_id));
                b.extend_from_slice(&k.private);
            }
            f.set(8, b.to_vec());
        }
        if !self.one_time_mlkem.is_empty() {
            let mut b = Zeroizing::new(Vec::new());
            for k in &self.one_time_mlkem {
                b.extend_from_slice(&be32(k.key_id));
                b.extend_from_slice(&k.private);
            }
            f.set(9, b.to_vec());
        }
        f.set(10, be32(self.next_key_id));
        f.set(11, be32(self.next_batch_id));
        let mut b = Vec::new();
        for blob in &self.bundles {
            b.extend_from_slice(&be32(blob.len() as u32));
            b.extend_from_slice(blob);
        }
        f.set(12, b);
        if !self.seen_handshakes.is_empty() {
            f.set(13, self.seen_handshakes.iter().flatten().copied().collect::<Vec<u8>>());
        }
        encode(BlobType::DeviceKeys, &f).map(Zeroizing::new)
    }

    pub fn decode(blob: &[u8]) -> Result<Device> {
        let f = decode(blob, BlobType::DeviceKeys)?;
        let key32 = |b: &[u8]| -> Result<Zeroizing<[u8; 32]>> { Ok(Zeroizing::new(arr32(b)?)) };
        let chunks = |tag: u8, size: usize| -> Result<Vec<&[u8]>> {
            match f.get(tag) {
                None => Ok(Vec::new()),
                Some(b) if b.len() % size == 0 => Ok(b.chunks(size).collect()),
                Some(_) => Err(Error::Malformed),
            }
        };

        let mut bundles = Vec::new();
        let mut rest = f.req(12)?;
        while !rest.is_empty() {
            let n = read_be32(rest)? as usize;
            let blob = rest.get(4..4 + n).ok_or(Error::Malformed)?;
            decode(blob, BlobType::Bundle)?;
            bundles.push(blob.to_vec());
            rest = &rest[4 + n..];
        }
        let newest = BundleContent::from_fields(&decode(bundles.last().ok_or(Error::Malformed)?, BlobType::Bundle)?)?;
        let identity_private = key32(f.req(3)?)?;
        if f.req(4)?.len() != MLDSA_SK_SIZE || x25519_public(&identity_private) != newest.identity_key {
            return Err(Error::Malformed);
        }
        let identity = Identity {
            identity_public: newest.identity_key,
            identity_private,
            signing_public: newest.signing_key.clone(),
            signing_private: Zeroizing::new(f.req(4)?.to_vec()),
        };

        let spks = chunks(5, 52)?
            .into_iter()
            .map(|c| {
                let private = key32(&c[4..36])?;
                Ok(SignedPrekey {
                    id: read_be32(c)?,
                    public: x25519_public(&private),
                    private,
                    created: read_be64(&c[36..])?,
                    expires: read_be64(&c[44..])?,
                })
            })
            .collect::<Result<Vec<_>>>()?;
        let last_resort = chunks(6, 4 + MLKEM_DK_SIZE + 16)?
            .into_iter()
            .map(|c| {
                let private = Zeroizing::new(c[4..4 + MLKEM_DK_SIZE].to_vec());
                Ok(LastResortPqPrekey {
                    id: read_be32(c)?,
                    public: mlkem_public_of(&private)?.to_vec(),
                    private,
                    created: read_be64(&c[4 + MLKEM_DK_SIZE..])?,
                    expires: read_be64(&c[12 + MLKEM_DK_SIZE..])?,
                })
            })
            .collect::<Result<Vec<_>>>()?;
        let sealed = chunks(7, 36 + MLKEM_DK_SIZE + 8)?
            .into_iter()
            .map(|c| {
                let x25519_private = key32(&c[4..36])?;
                let kem_private = Zeroizing::new(c[36..36 + MLKEM_DK_SIZE].to_vec());
                Ok(SealedSenderKeys {
                    id: read_be32(c)?,
                    x25519_public: x25519_public(&x25519_private),
                    x25519_private,
                    kem_public: mlkem_public_of(&kem_private)?.to_vec(),
                    kem_private,
                    expires: read_be64(&c[36 + MLKEM_DK_SIZE..])?,
                })
            })
            .collect::<Result<Vec<_>>>()?;
        let one_time_x25519 = chunks(8, 36)?
            .into_iter()
            .map(|c| {
                let private = key32(&c[4..])?;
                Ok(OneTimeKey {
                    key_id: read_be32(c)?,
                    public: x25519_public(&private).to_vec(),
                    private: Zeroizing::new(private.to_vec()),
                })
            })
            .collect::<Result<Vec<_>>>()?;
        let one_time_mlkem = chunks(9, 4 + MLKEM_DK_SIZE)?
            .into_iter()
            .map(|c| {
                let private = Zeroizing::new(c[4..].to_vec());
                Ok(OneTimeKey { key_id: read_be32(c)?, public: mlkem_public_of(&private)?.to_vec(), private })
            })
            .collect::<Result<Vec<_>>>()?;
        let seen_handshakes = chunks(13, 32)?.into_iter().map(arr32).collect::<Result<VecDeque<_>>>()?;
        if spks.is_empty() || last_resort.is_empty() || sealed.is_empty() {
            return Err(Error::Malformed);
        }
        Ok(Device {
            user: f.req(1)?.to_vec(),
            device: f.req(2)?.to_vec(),
            identity,
            spks,
            last_resort,
            sealed,
            one_time_x25519,
            one_time_mlkem,
            next_key_id: read_be32(f.req(10)?)?,
            next_batch_id: read_be32(f.req(11)?)?,
            bundles,
            seen_handshakes,
        })
    }
}

impl Clone for Device {
    fn clone(&self) -> Self {
        self.clone_keys()
    }
}

impl OwnKeys for Device {
    fn bundle(&self, spk_id: u32) -> Option<Vec<u8>> {
        self.bundles
            .iter()
            .find(|b| {
                decode(b, BlobType::Bundle)
                    .ok()
                    .and_then(|f| f.get(5).and_then(|v| read_be32(v).ok()))
                    == Some(spk_id)
            })
            .cloned()
    }

    fn signed_prekey(&self, spk_id: u32) -> Option<(Zeroizing<[u8; 32]>, [u8; 32])> {
        self.spks.iter().find(|k| k.id == spk_id).map(|k| (k.private.clone(), k.public))
    }

    fn last_resort_private(&self, id: u32) -> Option<Zeroizing<Vec<u8>>> {
        self.last_resort.iter().find(|k| k.id == id).map(|k| k.private.clone())
    }

    fn one_time_mlkem_private(&self, id: u32) -> Option<Zeroizing<Vec<u8>>> {
        self.one_time_mlkem.iter().find(|k| k.key_id == id).map(|k| k.private.clone())
    }

    fn one_time_x25519_private(&self, id: u32) -> Option<Zeroizing<[u8; 32]>> {
        self.one_time_x25519
            .iter()
            .find(|k| k.key_id == id)
            .and_then(|k| arr32(&k.private).ok().map(Zeroizing::new))
    }
}

/// What to send for one message.
pub struct Outgoing {
    /// The handshake, attached until the peer has replied once.
    pub handshake: Option<Vec<u8>>,
    pub message: Vec<u8>,
}

/// A session party: `(user, device)`.
pub type Party = (Vec<u8>, Vec<u8>);

/// An end-to-end session with one peer device.
#[derive(Clone)]
pub struct Session {
    state: RatchetState,
    pending_handshake: Option<Vec<u8>>,
}

impl Session {
    /// Starts a session with `peer` (a bundle the caller verified with
    /// `verify_bundle` and pinned). One-time keys are optional and are
    /// checked here against the peer's signing key.
    pub fn initiate(
        device: &Device,
        peer: &BundleContent,
        one_time_x25519: Option<&ServedKey>,
        one_time_mlkem: Option<&ServedKey>,
        now: u64,
        rng: &mut dyn Random,
    ) -> Result<Session> {
        if let Some(k) = one_time_x25519 {
            verify_served_key(k, KIND_X25519, &peer.signing_key)?;
        }
        if let Some(k) = one_time_mlkem {
            verify_served_key(k, KIND_MLKEM768, &peer.signing_key)?;
        }
        let init = initiate(&device.identity, &device.user, &device.device, peer, one_time_x25519, one_time_mlkem, rng)?;
        let state = RatchetState::init_initiator(
            &init.root_key,
            init.session_ad,
            &init.pq_ratchet_public,
            init.pq_ratchet_private,
            &init.peer_spk,
            rng,
            now,
        )?;
        Ok(Session { state, pending_handshake: Some(init.handshake) })
    }

    /// The two parties the session AD names, `(user, device)` each:
    /// initiator first, responder second.
    pub fn parties(&self) -> Result<(Party, Party)> {
        let ad = self.state.session_ad();
        let mut rest = ad.strip_prefix(b"SkylarAD2".as_slice()).ok_or(Error::Malformed)?;
        let mut parts: Vec<&[u8]> = Vec::with_capacity(8);
        for _ in 0..8 {
            let n = u16::from_be_bytes(rest.get(..2).ok_or(Error::Malformed)?.try_into().map_err(|_| Error::Malformed)?)
                as usize;
            parts.push(rest.get(2..2 + n).ok_or(Error::Malformed)?);
            rest = &rest[2 + n..];
        }
        if !rest.is_empty() {
            return Err(Error::Malformed);
        }
        Ok(((parts[4].to_vec(), parts[5].to_vec()), (parts[6].to_vec(), parts[7].to_vec())))
    }

    /// `true` when this session is between `own` and `peer` (either side may
    /// have started it). Both are `(user, device)`.
    pub fn is_between(&self, own: (&[u8], &[u8]), peer: (&[u8], &[u8])) -> bool {
        match self.parties() {
            Ok(((ua, da), (ub, db))) => {
                let a = (ua.as_slice(), da.as_slice());
                let b = (ub.as_slice(), db.as_slice());
                (a == own && b == peer) || (a == peer && b == own)
            }
            Err(_) => false,
        }
    }

    /// The handshake still attached to every message (the peer has not
    /// replied yet).
    pub fn pending_handshake(&self) -> Option<&[u8]> {
        self.pending_handshake.as_deref()
    }

    /// `false` for a responder that has not received anything yet.
    pub fn can_send(&self) -> bool {
        self.state.can_send()
    }

    /// Pads and encrypts `payload`.
    pub fn encrypt(&mut self, payload: &[u8]) -> Result<Outgoing> {
        let padded = pad(payload)?;
        let (state, message) = self.state.encrypt(&padded)?;
        self.state = state;
        Ok(Outgoing { handshake: self.pending_handshake.clone(), message })
    }

    /// Decrypts and unpads a message. The first successful decrypt also
    /// drops the pending handshake: the peer has the session.
    pub fn decrypt(&mut self, message: &[u8], now: u64, rng: &mut dyn Random) -> Result<Zeroizing<Vec<u8>>> {
        let (state, padded) = self.state.decrypt(message, rng, now)?;
        let payload = unpad(&padded)?;
        self.state = state;
        self.pending_handshake = None;
        Ok(payload)
    }

    /// SessionState blob (0x05). Secret: keep it in protected storage.
    pub fn encode(&self) -> Result<Zeroizing<Vec<u8>>> {
        self.state.encode(self.pending_handshake.as_deref())
    }

    pub fn decode(blob: &[u8]) -> Result<Session> {
        let (state, pending_handshake) = RatchetState::decode(blob)?;
        Ok(Session { state, pending_handshake })
    }
}
