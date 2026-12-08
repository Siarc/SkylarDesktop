//! Double Ratchet v2 with the post-quantum step (FORMATS section 8).
//!
//! Every operation works on a copy and returns the new state only on success:
//! a refused message never changes the state. The caller stores the new state
//! before it sends a message or shows a plaintext.
//!
//! Draw order: `init_initiator` new ratchet key (32); decrypt with a DH step:
//! new ratchet key (32), then, if a PQ step is due, KEM m (32) and the new
//! ML-KEM key d (32) z (32).

use std::collections::VecDeque;

use zeroize::{Zeroize, Zeroizing};

use super::encoding::{arr32, be32, be64, decode, encode, read_be32, read_be64, BlobType, Fields};
use super::kdf::{d4_root_step, d5_chain_step, d6_message_key, d7_message_ad, d8_pq_key_id};
use super::keys::mlkem_pair;
use crate::error::{Error, Result};
use crate::pq::{self, MLKEM_CT_SIZE, MLKEM_DK_SIZE, MLKEM_EK_SIZE};
use crate::primitives::{aes256gcm_open, aes256gcm_seal, x25519, x25519_public};
use crate::rng::{draw32, Random};

pub const MAX_SKIP: u32 = 2000;
pub const REKEY_MESSAGES: u32 = 50;
pub const REKEY_SECONDS: u64 = 86_400;
const PQ_FIELD_SIZE: usize = 8 + MLKEM_CT_SIZE + MLKEM_EK_SIZE;

struct Skipped {
    dh: [u8; 32],
    n: u32,
    mk: Zeroizing<[u8; 32]>,
}

impl Clone for Skipped {
    fn clone(&self) -> Self {
        Skipped { dh: self.dh, n: self.n, mk: self.mk.clone() }
    }
}

/// One side's ratchet state for one peer device.
#[derive(Clone)]
pub struct RatchetState {
    ad: Vec<u8>,
    rk: Zeroizing<[u8; 32]>,
    dhs_private: Zeroizing<[u8; 32]>,
    dhs_public: [u8; 32],
    dhr: Option<[u8; 32]>,
    cks: Option<Zeroizing<[u8; 32]>>,
    ns: u32,
    pn: u32,
    ckr: Option<Zeroizing<[u8; 32]>>,
    nr: u32,
    skipped: VecDeque<Skipped>,
    pq_peer_ek: Option<Vec<u8>>,
    /// Own ML-KEM keys, oldest first, at most 2: `(D8 id, dk)`.
    own_pq: Vec<([u8; 8], Zeroizing<Vec<u8>>)>,
    pending_pq: Option<Vec<u8>>,
    sent_since_pq: u32,
    last_pq: u64,
    did_pq: bool,
}

impl core::fmt::Debug for RatchetState {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.debug_struct("RatchetState")
            .field("ns", &self.ns)
            .field("nr", &self.nr)
            .field("pn", &self.pn)
            .field("skipped", &self.skipped.len())
            .finish_non_exhaustive()
    }
}

fn seal(mk: &[u8; 32], ad: &[u8], pt: &[u8]) -> Result<Vec<u8>> {
    let (key, nonce) = d6_message_key(mk)?;
    aes256gcm_seal(&key, &nonce, ad, pt)
}

fn open(mk: &[u8; 32], ad: &[u8], ct: &[u8]) -> Result<Zeroizing<Vec<u8>>> {
    let (key, nonce) = d6_message_key(mk)?;
    aes256gcm_open(&key, &nonce, ad, ct)
}

impl RatchetState {
    fn empty(ad: Vec<u8>, rk: Zeroizing<[u8; 32]>, dhs_private: Zeroizing<[u8; 32]>, dhs_public: [u8; 32], now: u64) -> Self {
        RatchetState {
            ad,
            rk,
            dhs_private,
            dhs_public,
            dhr: None,
            cks: None,
            ns: 0,
            pn: 0,
            ckr: None,
            nr: 0,
            skipped: VecDeque::new(),
            pq_peer_ek: None,
            own_pq: Vec::new(),
            pending_pq: None,
            sent_since_pq: 0,
            last_pq: now,
            did_pq: false,
        }
    }

    /// Initiator start, after PQXDH: sends right away.
    pub fn init_initiator(
        rk0: &[u8; 32],
        ad: Vec<u8>,
        own_pq_ek: &[u8],
        own_pq_dk: Zeroizing<Vec<u8>>,
        peer_spk: &[u8; 32],
        rng: &mut dyn Random,
        now: u64,
    ) -> Result<RatchetState> {
        let private = draw32(rng)?;
        let public = x25519_public(&private);
        let (rk, cks) = d4_root_step(rk0, &x25519(&private, peer_spk), None)?;
        let mut s = RatchetState::empty(ad, rk, private, public, now);
        s.dhr = Some(*peer_spk);
        s.cks = Some(cks);
        s.own_pq = vec![(d8_pq_key_id(own_pq_ek), own_pq_dk)];
        Ok(s)
    }

    /// Responder start: its signed prekey is its first ratchet key. It can
    /// send only after its first receive.
    pub fn init_responder(
        rk0: &[u8; 32],
        ad: Vec<u8>,
        peer_pq_ek: Vec<u8>,
        spk_private: Zeroizing<[u8; 32]>,
        spk_public: [u8; 32],
        now: u64,
    ) -> RatchetState {
        let mut s = RatchetState::empty(ad, Zeroizing::new(*rk0), spk_private, spk_public, now);
        s.pq_peer_ek = Some(peer_pq_ek);
        s
    }

    pub fn can_send(&self) -> bool {
        self.cks.is_some()
    }

    /// The session AD (D2), which names both parties.
    pub fn session_ad(&self) -> &[u8] {
        &self.ad
    }

    /// Encrypts one message. Returns the new state and the RatchetMessage blob.
    pub fn encrypt(&self, plaintext: &[u8]) -> Result<(RatchetState, Vec<u8>)> {
        let cks = self.cks.as_ref().ok_or(Error::NoSendingChain)?;
        if self.ns == u32::MAX {
            return Err(Error::CounterExhausted);
        }
        let mut s = self.clone();
        let (mk, next) = d5_chain_step(cks);
        s.cks = Some(next);
        let mut header = Fields::new();
        header.set(1, s.dhs_public);
        header.set(2, be32(s.ns));
        header.set(3, be32(s.pn));
        if let Some(pq) = &s.pending_pq {
            header.set(4, pq.clone());
        }
        let ct = seal(&mk, &d7_message_ad(&s.ad, &header)?, plaintext)?;
        header.set(5, ct);
        s.ns += 1;
        s.sent_since_pq = s.sent_since_pq.saturating_add(1);
        Ok((s, encode(BlobType::RatchetMessage, &header)?))
    }

    fn skip(&mut self, until: u32) -> Result<()> {
        let Some(mut ckr) = self.ckr.take() else { return Ok(()) };
        if until > self.nr.saturating_add(MAX_SKIP) {
            self.ckr = Some(ckr);
            return Err(Error::TooManySkipped);
        }
        let dh = self.dhr.unwrap_or_default();
        while self.nr < until {
            let (mk, next) = d5_chain_step(&ckr);
            ckr = next;
            self.skipped.push_back(Skipped { dh, n: self.nr, mk });
            self.nr += 1;
            if self.skipped.len() > MAX_SKIP as usize {
                self.skipped.pop_front();
            }
        }
        self.ckr = Some(ckr);
        Ok(())
    }

    /// Decrypts one RatchetMessage blob. Returns the new state and the
    /// plaintext; on any error the old state stays valid.
    pub fn decrypt(&self, blob: &[u8], rng: &mut dyn Random, now: u64) -> Result<(RatchetState, Zeroizing<Vec<u8>>)> {
        let f = decode(blob, BlobType::RatchetMessage)?;
        let dh = arr32(f.req(1)?)?;
        let n = read_be32(f.req(2)?)?;
        let pn = read_be32(f.req(3)?)?;
        let ct = f.req(5)?;
        let header = f.range(1, 4);
        let ad = d7_message_ad(&self.ad, &header)?;
        let mut s = self.clone();

        if let Some(i) = s.skipped.iter().position(|k| k.dh == dh && k.n == n) {
            let pt = open(&s.skipped[i].mk, &ad, ct)?;
            s.skipped.remove(i);
            return Ok((s, pt));
        }

        if s.dhr != Some(dh) {
            s.skip(pn)?;
            s.pn = s.ns;
            s.ns = 0;
            s.nr = 0;
            s.dhr = Some(dh);
            let mut ss_recv = None;
            if let Some(pqf) = f.get(4) {
                let (kem_for, rest) = pqf.split_at(8);
                let (kct, kek) = rest.split_at(MLKEM_CT_SIZE);
                let idx = s
                    .own_pq
                    .iter()
                    .position(|(id, _)| id == kem_for)
                    .ok_or(Error::UnknownPqKey)?;
                ss_recv = Some(pq::mlkem_decaps(&s.own_pq[idx].1, kct)?);
                s.own_pq.drain(..idx); // older keys are never used again
                if !pq::mlkem_ek_valid(kek) {
                    return Err(Error::Malformed);
                }
                s.pq_peer_ek = Some(kek.to_vec());
            }
            let (rk, ckr) = d4_root_step(&s.rk, &x25519(&s.dhs_private, &dh), ss_recv.as_deref())?;
            s.rk = rk;
            s.ckr = Some(ckr);

            let new_private = draw32(rng)?;
            let due = s.pq_peer_ek.is_some()
                && (!s.did_pq
                    || s.sent_since_pq >= REKEY_MESSAGES
                    || now.saturating_sub(s.last_pq) >= REKEY_SECONDS);
            let mut ss_send = None;
            s.pending_pq = None;
            if due {
                let target = s.pq_peer_ek.clone().expect("checked above");
                let m = draw32(rng)?;
                let (ss, kct2) = pq::mlkem_encaps(&target, &m)?;
                let (ek_new, dk_new) = mlkem_pair(rng)?;
                s.own_pq.push((d8_pq_key_id(&ek_new), dk_new));
                while s.own_pq.len() > 2 {
                    s.own_pq.remove(0);
                }
                s.pending_pq = Some([&d8_pq_key_id(&target)[..], &kct2, &ek_new].concat());
                s.sent_since_pq = 0;
                s.last_pq = now;
                s.did_pq = true;
                ss_send = Some(ss);
            }
            s.dhs_public = x25519_public(&new_private);
            let (rk, cks) = d4_root_step(&s.rk, &x25519(&new_private, &dh), ss_send.as_deref())?;
            s.dhs_private = new_private;
            s.rk = rk;
            s.cks = Some(cks);
        }

        if n < s.nr {
            return Err(Error::OldMessage);
        }
        s.skip(n)?;
        let ckr = s.ckr.as_ref().ok_or(Error::Malformed)?;
        let (mk, next) = d5_chain_step(ckr);
        s.ckr = Some(next);
        s.nr += 1;
        let pt = open(&mk, &ad, ct)?;
        Ok((s, pt))
    }

    /// SessionState blob (0x05); `pending_handshake` is field 18.
    pub fn encode(&self, pending_handshake: Option<&[u8]>) -> Result<Zeroizing<Vec<u8>>> {
        let mut f = Fields::new();
        f.set(1, self.ad.clone());
        f.set(2, *self.rk);
        f.set(3, *self.dhs_private);
        f.set(4, self.dhs_public);
        if let Some(d) = self.dhr {
            f.set(5, d);
        }
        if let Some(c) = &self.cks {
            f.set(6, **c);
        }
        f.set(7, be32(self.ns));
        f.set(8, be32(self.pn));
        if let Some(c) = &self.ckr {
            f.set(9, **c);
        }
        f.set(10, be32(self.nr));
        if !self.skipped.is_empty() {
            let mut b = Vec::with_capacity(68 * self.skipped.len());
            for k in &self.skipped {
                b.extend_from_slice(&k.dh);
                b.extend_from_slice(&be32(k.n));
                b.extend_from_slice(k.mk.as_ref());
            }
            f.set(11, b);
        }
        if let Some(ek) = &self.pq_peer_ek {
            f.set(12, ek.clone());
        }
        if !self.own_pq.is_empty() {
            let mut b = Vec::with_capacity(2408 * self.own_pq.len());
            for (id, dk) in &self.own_pq {
                b.extend_from_slice(id);
                b.extend_from_slice(dk);
            }
            f.set(13, b);
        }
        if let Some(p) = &self.pending_pq {
            f.set(14, p.clone());
        }
        f.set(15, be32(self.sent_since_pq));
        f.set(16, be64(self.last_pq));
        f.set(17, [u8::from(self.did_pq)]);
        if let Some(h) = pending_handshake {
            f.set(18, h.to_vec());
        }
        encode(BlobType::SessionState, &f).map(Zeroizing::new)
    }

    /// Decodes a SessionState blob; returns the state and field 18.
    pub fn decode(blob: &[u8]) -> Result<(RatchetState, Option<Vec<u8>>)> {
        let f = decode(blob, BlobType::SessionState)?;
        let key = |b: &[u8]| -> Result<Zeroizing<[u8; 32]>> { Ok(Zeroizing::new(arr32(b)?)) };
        let mut skipped = VecDeque::new();
        if let Some(b) = f.get(11) {
            if b.len() % 68 != 0 {
                return Err(Error::Malformed);
            }
            for c in b.chunks(68) {
                skipped.push_back(Skipped { dh: arr32(&c[..32])?, n: read_be32(&c[32..36])?, mk: key(&c[36..])? });
            }
        }
        let mut own_pq = Vec::new();
        if let Some(b) = f.get(13) {
            if b.len() % (8 + MLKEM_DK_SIZE) != 0 {
                return Err(Error::Malformed);
            }
            for c in b.chunks(8 + MLKEM_DK_SIZE) {
                let mut id = [0u8; 8];
                id.copy_from_slice(&c[..8]);
                own_pq.push((id, Zeroizing::new(c[8..].to_vec())));
            }
        }
        if f.get(14).is_some_and(|p| p.len() != PQ_FIELD_SIZE) {
            return Err(Error::Malformed);
        }
        let did_pq = match f.req(17)?[0] {
            0 => false,
            1 => true,
            _ => return Err(Error::Malformed),
        };
        let state = RatchetState {
            ad: f.req(1)?.to_vec(),
            rk: key(f.req(2)?)?,
            dhs_private: key(f.req(3)?)?,
            dhs_public: arr32(f.req(4)?)?,
            dhr: f.get(5).map(arr32).transpose()?,
            cks: f.get(6).map(key).transpose()?,
            ns: read_be32(f.req(7)?)?,
            pn: read_be32(f.req(8)?)?,
            ckr: f.get(9).map(key).transpose()?,
            nr: read_be32(f.req(10)?)?,
            skipped,
            pq_peer_ek: f.get(12).map(<[u8]>::to_vec),
            own_pq,
            pending_pq: f.get(14).map(<[u8]>::to_vec),
            sent_since_pq: read_be32(f.req(15)?)?,
            last_pq: read_be64(f.req(16)?)?,
            did_pq,
        };
        Ok((state, f.get(18).map(<[u8]>::to_vec)))
    }
}

impl Drop for RatchetState {
    fn drop(&mut self) {
        self.ad.zeroize();
    }
}
