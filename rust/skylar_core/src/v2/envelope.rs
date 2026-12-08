//! Multi-device envelope: one message for many recipient devices (a Skylar
//! extension of v2; skylar-crypto's spec has one RatchetMessage per device).
//!
//! The content is padded and encrypted **once** under a fresh random message
//! key `K`; each recipient device gets `K` through its own 1:1 session. The
//! layout follows OMEMO, with v2 sessions (PQXDH + Double Ratchet with PQ
//! steps). Group messages reuse it: one entry per member device.
//!
//! # Format (normative)
//!
//! Blobs use the v2 encoding (`0x02 ‖ type ‖ TLV fields`, `encoding.rs`).
//!
//! **Envelope (0x20):** 1 sender user (≤ 1024) · 2 sender device (≤ 256) ·
//! 3 conversation (≤ 1024: the peer's or room's bare JID the message is
//! addressed to) · 4 commitment (32) · 5 recipients: `BE32(len) ‖
//! EnvelopeRecipient` each, sorted by (user, device) bytes, no duplicates,
//! 1 to [`MAX_RECIPIENTS`], never the sender device itself · 6
//! `AES-256-GCM(Pad(content)) ‖ tag`.
//!
//! **EnvelopeRecipient (0x21):** 1 user · 2 device · 3 Handshake blob (0x03,
//! optional: the sender's session with this device is not confirmed yet) ·
//! 4 RatchetMessage blob (0x04) carrying the key payload.
//!
//! **SessionRecord (0x22):** 1 sessions with one peer device, active first:
//! `BE32(len) ‖ SessionState (0x05)` each, at most [`MAX_RECORD_SESSIONS`].
//!
//! Derivations (`LP` = BE16 length ‖ bytes, as D2):
//!
//! | # | Value | Definition |
//! |---|---|---|
//! | E1 | Commitment | `SHA-256("Skylar_EnvelopeCommit_v2" ‖ K)` |
//! | E2 | Header AD | `"SkylarEnvelope2" ‖ LP(sender user) ‖ LP(sender device) ‖ LP(conversation) ‖ commitment ‖ BE32(n) ‖ (LP(user_i) ‖ LP(device_i))` for the n recipients in order |
//! | E3 | Binding (per recipient) | `SHA-256(header AD ‖ LP(that recipient's handshake, empty when absent))[0:24]` |
//! | E4 | Key payload | `K ‖ binding` (56 bytes), encrypted by the recipient's session (which pads it to 64) |
//! | E5 | Content key | `HKDF(Z32, K, "Skylar_Envelope_v2", 44)` → AES key `[0:32]`, nonce `[32:44]`; AD = header AD |
//!
//! The commitment makes every recipient open the same content: a sender
//! can't hand different devices different keys that each decrypt the same
//! ciphertext (AES-GCM alone is not key-committing). The binding ties each
//! key payload to this header, so it can't be moved to another envelope,
//! conversation or recipient list.
//!
//! Draw order for [`seal`]: `K` (32). Sessions draw nothing when encrypting.
//!
//! # State
//!
//! Every function works on copies and changes the caller's device and
//! records only on success. A peer device may have more than one session
//! (both sides started one at the same time, or the peer reinstalled): the
//! [`SessionRecord`] keeps the newest few, sends on the active one and, when
//! an older one decrypts a message, makes it active again, so simultaneous
//! starts converge.

use zeroize::Zeroizing;

use super::device::{Device, Session};
use super::encoding::{be32, decode, encode, read_be32, BlobType, Fields};
use super::kdf::Z32;
use super::keys::BundleContent;
use super::padding::{pad, unpad};
use crate::error::{Error, Result};
use crate::primitives::{aes256gcm_open, aes256gcm_seal, hkdf_sha256, sha256};
use crate::rng::{draw32, Random};

/// Most recipient devices in one envelope (a few hundred group members'
/// devices, with room to spare).
pub const MAX_RECIPIENTS: usize = 1000;
/// Largest content: padded, it fills the largest single bucket (256 KiB).
pub const MAX_CONTENT: usize = 262_140;
/// Sessions kept per peer device.
pub const MAX_RECORD_SESSIONS: usize = 3;

const LABEL_KEY: &[u8] = b"Skylar_Envelope_v2";
const LABEL_COMMIT: &[u8] = b"Skylar_EnvelopeCommit_v2";
const AD_PREFIX: &[u8] = b"SkylarEnvelope2";
const BINDING_SIZE: usize = 24;
const KEY_PAYLOAD_SIZE: usize = 32 + BINDING_SIZE;

/// One recipient device's part of an envelope.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RecipientEntry {
    pub user: Vec<u8>,
    pub device: Vec<u8>,
    /// The sender's handshake, until this device has replied once.
    pub handshake: Option<Vec<u8>>,
    /// RatchetMessage carrying the key payload (E4).
    pub key_message: Vec<u8>,
}

/// A decoded envelope. Nothing in it is secret; [`open`] checks it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Envelope {
    pub sender_user: Vec<u8>,
    pub sender_device: Vec<u8>,
    pub conversation: Vec<u8>,
    pub commitment: [u8; 32],
    /// Sorted by (user, device), no duplicates.
    pub recipients: Vec<RecipientEntry>,
    pub content: Vec<u8>,
}

fn lp(out: &mut Vec<u8>, x: &[u8]) {
    out.extend_from_slice(&(x.len() as u16).to_be_bytes());
    out.extend_from_slice(x);
}

fn check_ids(user: &[u8], device: &[u8]) -> Result<()> {
    if user.is_empty() || user.len() > 1024 || device.is_empty() || device.len() > 256 {
        return Err(Error::InvalidLength);
    }
    Ok(())
}

fn ct_eq(a: &[u8], b: &[u8]) -> bool {
    a.len() == b.len() && a.iter().zip(b).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0
}

fn commitment_of(k: &[u8; 32]) -> [u8; 32] {
    let mut input = Zeroizing::new(Vec::with_capacity(LABEL_COMMIT.len() + 32));
    input.extend_from_slice(LABEL_COMMIT);
    input.extend_from_slice(k);
    sha256(&input)
}

fn content_key(k: &[u8]) -> Result<(Zeroizing<[u8; 32]>, [u8; 12])> {
    let mut okm = Zeroizing::new([0u8; 44]);
    hkdf_sha256(&Z32, k, LABEL_KEY, okm.as_mut())?;
    let mut key = Zeroizing::new([0u8; 32]);
    key.copy_from_slice(&okm[..32]);
    let mut nonce = [0u8; 12];
    nonce.copy_from_slice(&okm[32..]);
    Ok((key, nonce))
}

/// E2 over the given parts.
fn header_ad<'a>(
    sender_user: &[u8],
    sender_device: &[u8],
    conversation: &[u8],
    commitment: &[u8; 32],
    recipients: impl ExactSizeIterator<Item = (&'a [u8], &'a [u8])>,
) -> Vec<u8> {
    let mut ad = AD_PREFIX.to_vec();
    lp(&mut ad, sender_user);
    lp(&mut ad, sender_device);
    lp(&mut ad, conversation);
    ad.extend_from_slice(commitment);
    ad.extend_from_slice(&be32(recipients.len() as u32));
    for (user, device) in recipients {
        lp(&mut ad, user);
        lp(&mut ad, device);
    }
    ad
}

fn binding_of(ad: &[u8], handshake: Option<&[u8]>) -> [u8; BINDING_SIZE] {
    let mut input = ad.to_vec();
    lp(&mut input, handshake.unwrap_or_default());
    let mut b = [0u8; BINDING_SIZE];
    b.copy_from_slice(&sha256(&input)[..BINDING_SIZE]);
    b
}

impl Envelope {
    fn header_ad(&self) -> Vec<u8> {
        header_ad(
            &self.sender_user,
            &self.sender_device,
            &self.conversation,
            &self.commitment,
            self.recipients.iter().map(|r| (r.user.as_slice(), r.device.as_slice())),
        )
    }

    /// The entry for `(user, device)`, if the envelope has one.
    pub fn recipient(&self, user: &[u8], device: &[u8]) -> Option<&RecipientEntry> {
        self.recipients
            .binary_search_by(|r| (r.user.as_slice(), r.device.as_slice()).cmp(&(user, device)))
            .ok()
            .map(|i| &self.recipients[i])
    }

    /// Envelope blob (0x20).
    pub fn encode(&self) -> Result<Vec<u8>> {
        self.check()?;
        let mut list = Vec::new();
        for r in &self.recipients {
            let mut f = Fields::new();
            f.set(1, r.user.clone());
            f.set(2, r.device.clone());
            if let Some(h) = &r.handshake {
                f.set(3, h.clone());
            }
            f.set(4, r.key_message.clone());
            let blob = encode(BlobType::EnvelopeRecipient, &f)?;
            list.extend_from_slice(&be32(blob.len() as u32));
            list.extend_from_slice(&blob);
        }
        let mut f = Fields::new();
        f.set(1, self.sender_user.clone());
        f.set(2, self.sender_device.clone());
        f.set(3, self.conversation.clone());
        f.set(4, self.commitment);
        f.set(5, list);
        f.set(6, self.content.clone());
        encode(BlobType::Envelope, &f)
    }

    /// Decodes and checks the structure (ids, order, sizes). Says nothing
    /// about authenticity: that is [`open`]'s job.
    pub fn decode(blob: &[u8]) -> Result<Envelope> {
        let f = decode(blob, BlobType::Envelope)?;
        let mut recipients = Vec::new();
        let mut rest = f.req(5)?;
        while !rest.is_empty() {
            if recipients.len() == MAX_RECIPIENTS {
                return Err(Error::Malformed);
            }
            let n = read_be32(rest)? as usize;
            let blob = rest.get(4..4usize.checked_add(n).ok_or(Error::Malformed)?).ok_or(Error::Malformed)?;
            let r = decode(blob, BlobType::EnvelopeRecipient)?;
            recipients.push(RecipientEntry {
                user: r.req(1)?.to_vec(),
                device: r.req(2)?.to_vec(),
                handshake: r.get(3).map(<[u8]>::to_vec),
                key_message: r.req(4)?.to_vec(),
            });
            rest = &rest[4 + n..];
        }
        let env = Envelope {
            sender_user: f.req(1)?.to_vec(),
            sender_device: f.req(2)?.to_vec(),
            conversation: f.req(3)?.to_vec(),
            commitment: f.req(4)?.try_into().map_err(|_| Error::Malformed)?,
            recipients,
            content: f.req(6)?.to_vec(),
        };
        env.check().map_err(|_| Error::Malformed)?;
        Ok(env)
    }

    fn check(&self) -> Result<()> {
        if self.recipients.is_empty() || self.recipients.len() > MAX_RECIPIENTS {
            return Err(Error::InvalidLength);
        }
        let sender = (self.sender_user.as_slice(), self.sender_device.as_slice());
        let mut previous: Option<(&[u8], &[u8])> = None;
        for r in &self.recipients {
            let id = (r.user.as_slice(), r.device.as_slice());
            if previous.is_some_and(|p| p >= id) || id == sender {
                return Err(Error::Malformed);
            }
            previous = Some(id);
        }
        Ok(())
    }
}

/// The sessions with one peer device, active (newest used) first.
#[derive(Clone)]
pub struct SessionRecord {
    sessions: Vec<Session>,
}

impl SessionRecord {
    pub fn new(session: Session) -> SessionRecord {
        SessionRecord { sessions: vec![session] }
    }

    /// The session messages are sent on.
    pub fn active(&self) -> &Session {
        &self.sessions[0]
    }

    pub fn sessions(&self) -> &[Session] {
        &self.sessions
    }

    /// Makes `session` the active one, keeping the newest older ones.
    pub fn adopt(&mut self, session: Session) {
        self.sessions.insert(0, session);
        self.sessions.truncate(MAX_RECORD_SESSIONS);
    }

    fn promote(&mut self, index: usize, session: Session) {
        self.sessions.remove(index);
        self.sessions.insert(0, session);
    }

    /// SessionRecord blob (0x22). Secret: keep it in protected storage.
    pub fn encode(&self) -> Result<Zeroizing<Vec<u8>>> {
        let mut list = Zeroizing::new(Vec::new());
        for s in &self.sessions {
            let blob = s.encode()?;
            list.extend_from_slice(&be32(blob.len() as u32));
            list.extend_from_slice(&blob);
        }
        let mut f = Fields::new();
        f.set(1, list.to_vec());
        encode(BlobType::SessionRecord, &f).map(Zeroizing::new)
    }

    pub fn decode(blob: &[u8]) -> Result<SessionRecord> {
        let f = decode(blob, BlobType::SessionRecord)?;
        let mut sessions = Vec::new();
        let mut rest = f.req(1)?;
        while !rest.is_empty() {
            if sessions.len() == MAX_RECORD_SESSIONS {
                return Err(Error::Malformed);
            }
            let n = read_be32(rest)? as usize;
            let blob = rest.get(4..4usize.checked_add(n).ok_or(Error::Malformed)?).ok_or(Error::Malformed)?;
            sessions.push(Session::decode(blob)?);
            rest = &rest[4 + n..];
        }
        if sessions.is_empty() {
            return Err(Error::Malformed);
        }
        Ok(SessionRecord { sessions })
    }
}

/// One recipient device for [`seal`].
pub struct Recipient<'a> {
    pub user: &'a [u8],
    pub device: &'a [u8],
    /// Its sessions; the active one must be able to send. Advanced on
    /// success only.
    pub record: &'a mut SessionRecord,
}

/// Encrypts `content` once for every recipient device and returns the
/// Envelope blob. `conversation` is the bare JID the message is addressed to
/// (the peer, or the room). Recipients may come in any order; the sender's
/// own other devices are recipients like any other.
///
/// Persist every updated record before sending the envelope.
pub fn seal(
    sender_user: &[u8],
    sender_device: &[u8],
    conversation: &[u8],
    content: &[u8],
    recipients: &mut [Recipient<'_>],
    rng: &mut dyn Random,
) -> Result<Vec<u8>> {
    check_ids(sender_user, sender_device)?;
    if conversation.is_empty() || conversation.len() > 1024 || content.len() > MAX_CONTENT {
        return Err(Error::InvalidLength);
    }
    if recipients.is_empty() || recipients.len() > MAX_RECIPIENTS {
        return Err(Error::InvalidLength);
    }
    let mut order: Vec<usize> = (0..recipients.len()).collect();
    order.sort_by(|&a, &b| (recipients[a].user, recipients[a].device).cmp(&(recipients[b].user, recipients[b].device)));
    let own = (sender_user, sender_device);
    for (i, &idx) in order.iter().enumerate() {
        let r = &recipients[idx];
        check_ids(r.user, r.device)?;
        let id = (r.user, r.device);
        if id == own || (i > 0 && (recipients[order[i - 1]].user, recipients[order[i - 1]].device) == id) {
            return Err(Error::Malformed);
        }
        let session = r.record.active();
        if !session.is_between(own, id) {
            return Err(Error::WrongIdentity);
        }
        if !session.can_send() {
            return Err(Error::NoSendingChain);
        }
    }

    let k = draw32(rng)?;
    let commitment = commitment_of(&k);
    let ad = header_ad(
        sender_user,
        sender_device,
        conversation,
        &commitment,
        order.iter().map(|&i| (recipients[i].user, recipients[i].device)),
    );
    let mut advanced = Vec::with_capacity(order.len());
    let mut entries = Vec::with_capacity(order.len());
    for &idx in &order {
        let r = &recipients[idx];
        let mut session = r.record.active().clone();
        let mut payload = Zeroizing::new(Vec::with_capacity(KEY_PAYLOAD_SIZE));
        payload.extend_from_slice(k.as_ref());
        payload.extend_from_slice(&binding_of(&ad, session.pending_handshake()));
        let out = session.encrypt(&payload)?;
        entries.push(RecipientEntry {
            user: r.user.to_vec(),
            device: r.device.to_vec(),
            handshake: out.handshake,
            key_message: out.message,
        });
        advanced.push((idx, session));
    }

    let (key, nonce) = content_key(k.as_ref())?;
    let ciphertext = aes256gcm_seal(&key, &nonce, &ad, &pad(content)?)?;
    let blob = Envelope {
        sender_user: sender_user.to_vec(),
        sender_device: sender_device.to_vec(),
        conversation: conversation.to_vec(),
        commitment,
        recipients: entries,
        content: ciphertext,
    }
    .encode()?;

    for (idx, session) in advanced {
        recipients[idx].record.sessions[0] = session;
    }
    Ok(blob)
}

/// What [`open`] returns.
pub struct Opened {
    /// The sender's sessions after this message: store it.
    pub record: SessionRecord,
    pub content: Zeroizing<Vec<u8>>,
    /// The envelope started a new session (the device's one-time keys it
    /// used are gone; store the device too).
    pub new_session: bool,
}

/// Checks the key payload (E3, E1) and decrypts the content (E5).
fn open_content(envelope: &Envelope, entry: &RecipientEntry, ad: &[u8], payload: &[u8]) -> Result<Zeroizing<Vec<u8>>> {
    if payload.len() != KEY_PAYLOAD_SIZE || !ct_eq(&payload[32..], &binding_of(ad, entry.handshake.as_deref())) {
        return Err(Error::Authentication);
    }
    let mut k = Zeroizing::new([0u8; 32]);
    k.copy_from_slice(&payload[..32]);
    if !ct_eq(&commitment_of(&k), &envelope.commitment) {
        return Err(Error::Authentication);
    }
    let (key, nonce) = content_key(k.as_ref())?;
    let padded = aes256gcm_open(&key, &nonce, ad, &envelope.content)?;
    unpad(&padded).map_err(|_| Error::Authentication)
}

/// Opens an envelope addressed to `device`.
///
/// `record` holds the sessions with the sender device, if any. When the
/// envelope starts a session that `record` can't read, the sender's
/// bundle is needed: pass its content as `initiator` (verified with
/// `verify_bundle` against the pinned signing key); without it the call
/// fails with [`Error::InitiatorBundleNeeded`] and changes nothing.
///
/// On success, store `Opened::record` and, when `new_session`, the device
/// (one-time keys consumed), before showing the content. On failure nothing
/// changes.
pub fn open(
    envelope: &Envelope,
    device: &mut Device,
    record: Option<&SessionRecord>,
    initiator: Option<&BundleContent>,
    now: u64,
    rng: &mut dyn Random,
) -> Result<Opened> {
    let own = (device.user().to_vec(), device.device_id().to_vec());
    let own = (own.0.as_slice(), own.1.as_slice());
    let sender = (envelope.sender_user.as_slice(), envelope.sender_device.as_slice());
    let entry = envelope.recipient(own.0, own.1).ok_or(Error::NotARecipient)?;
    let ad = envelope.header_ad();

    let mut error: Option<Error> = None;
    if let Some(record) = record {
        for (i, s) in record.sessions.iter().enumerate() {
            if !s.is_between(own, sender) {
                continue;
            }
            let mut session = s.clone();
            let result = session
                .decrypt(&entry.key_message, now, rng)
                .and_then(|payload| open_content(envelope, entry, &ad, &payload));
            match result {
                Ok(content) => {
                    let mut next = record.clone();
                    next.promote(i, session);
                    return Ok(Opened { record: next, content, new_session: false });
                }
                Err(e) => {
                    // A duplicate is the most useful thing to report.
                    if error.is_none() || e == Error::OldMessage {
                        error = Some(e);
                    }
                }
            }
        }
    }

    if let Some(handshake) = &entry.handshake {
        if !device.has_seen_handshake(handshake) {
            let initiator = initiator.ok_or(Error::InitiatorBundleNeeded)?;
            if (initiator.user.as_slice(), initiator.device.as_slice()) != sender {
                return Err(Error::WrongIdentity);
            }
            let mut next_device = device.clone();
            let (session, payload) = next_device.accept(initiator, handshake, &entry.key_message, now, rng)?;
            let content = open_content(envelope, entry, &ad, &payload)?;
            let next = match record {
                Some(r) => {
                    let mut r = r.clone();
                    r.adopt(session);
                    r
                }
                None => SessionRecord::new(session),
            };
            *device = next_device;
            return Ok(Opened { record: next, content, new_session: true });
        }
        return Err(error.unwrap_or(Error::Replay));
    }
    Err(error.unwrap_or(Error::NoSession))
}
