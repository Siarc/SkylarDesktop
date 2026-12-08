//! This device's end-to-end encryption keys for Dart, from the Skylar
//! encryption core (`rust/skylar_core`, `v2::Device`). All key logic lives
//! in the core; this file only converts between blobs and plain structs.
//!
//! State crosses the bridge as the DeviceKeys blob (`device_keys`). It holds
//! every private key of this device: the Dart side keeps it only in
//! protected storage, replaces it with the updated blob each call returns,
//! and wipes its copies after use. The bridge wipes the buffers it owns
//! (input blobs after decoding; the encoded blob is moved, not copied, into
//! the return value). flutter_rust_bridge's own transfer buffers are outside
//! its reach.
//!
//! Times are Unix seconds.
//!
//! Messages (second half of this file): sessions with peer devices travel
//! as SessionRecord blobs, one per peer `(user, device)`, and messages as
//! envelopes (`skylar_core::v2::envelope`, design in docs/E2EE_ENVELOPE.md).
//! Same rules as the device keys: every call takes the current blobs and
//! returns the updated ones, which the caller stores before it sends an
//! envelope or shows a decrypted message. A failed call changes nothing.
//! Errors are [`E2eeError`]: a kind and a short reason, never key material
//! or content.

use std::fmt;

use skylar_core::rng::OsRandom;
use skylar_core::v2::encoding::{decode, BlobType};
use skylar_core::v2::envelope::{self, Envelope, Recipient, SessionRecord};
use skylar_core::v2::{verify_bundle, BundleContent, Device, ServedKey, Session, KIND_MLKEM768, KIND_X25519};
use zeroize::Zeroize;

/// Kind of one-time prekey.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OneTimeKeyKind {
    X25519,
    MlKem768,
}

impl OneTimeKeyKind {
    fn code(self) -> u8 {
        match self {
            Self::X25519 => KIND_X25519,
            Self::MlKem768 => KIND_MLKEM768,
        }
    }
}

/// A newly created device.
pub struct CreatedDevice {
    /// DeviceKeys blob. Secret: store only in protected storage.
    pub device_keys: Vec<u8>,
    /// Signed bundle to upload to the key directory.
    pub bundle: Vec<u8>,
    /// When the bundle expires: the earlier of its signed prekey's and
    /// last-resort prekey's expiry.
    pub bundle_expires: u64,
}

/// The device's newest bundle.
pub struct DeviceBundle {
    pub bundle: Vec<u8>,
    /// The earlier of the signed prekey's and last-resort prekey's expiry.
    pub expires: u64,
}

/// One one-time key as the key directory stores and serves it.
pub struct OneTimeKeyUpload {
    /// Position in the batch (Merkle leaf index).
    pub index: u16,
    pub key_id: u32,
    /// Public key: 32 bytes (X25519) or 1184 bytes (ML-KEM-768).
    pub key: Vec<u8>,
    /// Merkle path to the batch root: sibling hashes bottom-up, 32 bytes
    /// each, concatenated.
    pub path: Vec<u8>,
}

/// Everything the key directory needs for one batch of one-time keys. All
/// public: the private halves stay in the DeviceKeys blob.
pub struct OneTimeKeyBatch {
    pub batch_id: u32,
    pub kind: OneTimeKeyKind,
    pub count: u16,
    /// Merkle root over the batch's keys (32 bytes).
    pub root: Vec<u8>,
    /// The device's ML-DSA-65 signature over the batch id, kind, count and
    /// root.
    pub signature: Vec<u8>,
    pub keys: Vec<OneTimeKeyUpload>,
}

/// Result of [`new_one_time_keys`].
pub struct NewOneTimeKeys {
    /// Updated DeviceKeys blob, now holding the batch's private keys. Store
    /// it before uploading the batch.
    pub device_keys: Vec<u8>,
    pub batch: OneTimeKeyBatch,
}

/// Result of [`maintain_device`].
pub struct MaintainedDevice {
    /// Updated DeviceKeys blob (unchanged when nothing was due).
    pub device_keys: Vec<u8>,
    /// A new bundle was made: upload it (see [`device_bundle`]).
    pub bundle_changed: bool,
}

/// Decodes the DeviceKeys blob and wipes the caller's buffer.
fn open(mut device_keys: Vec<u8>) -> anyhow::Result<Device> {
    let device = Device::decode(&device_keys);
    device_keys.zeroize();
    Ok(device?)
}

/// Encodes the DeviceKeys blob without leaving an unwiped copy behind.
fn seal(device: &Device) -> anyhow::Result<Vec<u8>> {
    let mut blob = device.encode()?;
    Ok(std::mem::take(&mut *blob))
}

fn bundle_of(device: &Device) -> anyhow::Result<DeviceBundle> {
    let bundle = device.bundle().to_vec();
    let content = BundleContent::from_fields(&decode(&bundle, BlobType::Bundle)?)?;
    Ok(DeviceBundle {
        bundle,
        expires: content.spk_expires.min(content.pq_expires),
    })
}

/// Creates this device's keys: identity, signed prekey, last-resort PQ
/// prekey, sealed-sender keys and the first bundle. `user` is the account
/// (the bundle names it), `device_id` this device's id (its XMPP resource).
pub fn create_device(user: String, device_id: String, now: u64) -> anyhow::Result<CreatedDevice> {
    let device = Device::create(user.as_bytes(), device_id.as_bytes(), now, &mut OsRandom)?;
    let DeviceBundle { bundle, expires } = bundle_of(&device)?;
    Ok(CreatedDevice {
        device_keys: seal(&device)?,
        bundle,
        bundle_expires: expires,
    })
}

/// The newest bundle and its expiry. Reads only; the blob is not changed.
pub fn device_bundle(device_keys: Vec<u8>) -> anyhow::Result<DeviceBundle> {
    bundle_of(&open(device_keys)?)
}

/// Makes `count` one-time keys of `kind` (1 to 1000 per batch; the device
/// holds at most 2000 of each kind) and signs the batch.
pub fn new_one_time_keys(device_keys: Vec<u8>, kind: OneTimeKeyKind, count: u16) -> anyhow::Result<NewOneTimeKeys> {
    let mut device = open(device_keys)?;
    let batch = device.new_batch(kind.code(), count, &mut OsRandom)?;
    let upload = OneTimeKeyBatch {
        batch_id: batch.batch_id,
        kind,
        count: batch.records.len() as u16,
        root: batch.root.to_vec(),
        signature: batch.signature.clone(),
        keys: batch
            .records
            .iter()
            .map(|r| OneTimeKeyUpload {
                index: r.index,
                key_id: r.key_id,
                key: r.key.clone(),
                path: r.path.clone(),
            })
            .collect(),
    };
    Ok(NewOneTimeKeys {
        device_keys: seal(&device)?,
        batch: upload,
    })
}

/// Rotates the signed prekey, last-resort prekey and sealed-sender keys
/// when due and drops expired ones. Call at start-up and about daily.
pub fn maintain_device(device_keys: Vec<u8>, now: u64) -> anyhow::Result<MaintainedDevice> {
    let mut device = open(device_keys)?;
    let bundle_changed = device.maintain(now, &mut OsRandom)?;
    Ok(MaintainedDevice {
        device_keys: seal(&device)?,
        bundle_changed,
    })
}

// ---------------------------------------------------------------------
// Sessions and envelopes
// ---------------------------------------------------------------------

/// What went wrong, for the app to act on.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum E2eeErrorKind {
    /// The envelope carries nothing for this device (not addressed to it, or
    /// it was removed from the sender's device list).
    NotForThisDevice,
    /// No session with the sending device and the envelope starts none: the
    /// sessions are out of step. Start a new session with that device.
    NoSession,
    /// The envelope starts a new session: call again with the sender
    /// device's bundle from the key directory.
    SenderBundleNeeded,
    /// The peer device's signing key differs from the pinned one: show
    /// "safety number changed" and ask the user before trusting it.
    SafetyNumberChanged,
    /// A bundle or session names another user or device than expected.
    WrongIdentity,
    /// The peer's bundle has expired: fetch it again.
    Expired,
    /// The bundle or a served one-time key failed its signature checks.
    BadBundle,
    /// Already received (replay or duplicate delivery): drop it silently.
    Duplicate,
    /// Tampered, forged or not decryptable with the sessions held.
    Undecryptable,
    /// A recipient's session can't send (start a new one).
    CannotSend,
    /// A blob or envelope does not decode.
    Malformed,
    /// An argument is empty, too long or too large.
    InvalidInput,
    /// The system random generator failed.
    Internal,
}

/// Error of the session and envelope calls. `reason` is a short fixed
/// description from the core; it never contains keys or content.
#[derive(Debug, Clone)]
pub struct E2eeError {
    pub kind: E2eeErrorKind,
    pub reason: String,
}

impl fmt::Display for E2eeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{:?}: {}", self.kind, self.reason)
    }
}

impl std::error::Error for E2eeError {}

impl E2eeError {
    fn new(kind: E2eeErrorKind, reason: impl Into<String>) -> Self {
        Self { kind, reason: reason.into() }
    }

    /// Maps a core error met while checking a peer's bundle or keys.
    fn from_bundle(e: skylar_core::Error) -> Self {
        use skylar_core::Error as C;
        match e {
            C::BadSignature | C::BadPath | C::Malformed => Self::new(E2eeErrorKind::BadBundle, e.to_string()),
            other => other.into(),
        }
    }
}

impl From<skylar_core::Error> for E2eeError {
    fn from(e: skylar_core::Error) -> Self {
        use skylar_core::Error as C;
        let kind = match e {
            C::NotARecipient => E2eeErrorKind::NotForThisDevice,
            C::NoSession => E2eeErrorKind::NoSession,
            C::InitiatorBundleNeeded => E2eeErrorKind::SenderBundleNeeded,
            C::SigningKeyChanged => E2eeErrorKind::SafetyNumberChanged,
            C::WrongIdentity | C::WrongInitiator => E2eeErrorKind::WrongIdentity,
            C::Expired => E2eeErrorKind::Expired,
            C::OldMessage | C::Replay => E2eeErrorKind::Duplicate,
            C::Authentication
            | C::BadSignature
            | C::BadPath
            | C::UnknownPqKey
            | C::UnknownPrekey
            | C::ZeroDh
            | C::TooManySkipped => E2eeErrorKind::Undecryptable,
            C::NoSendingChain | C::CounterExhausted => E2eeErrorKind::CannotSend,
            C::Malformed => E2eeErrorKind::Malformed,
            C::InvalidLength => E2eeErrorKind::InvalidInput,
            C::DigestMismatch => E2eeErrorKind::Undecryptable,
            C::Random | C::Io => E2eeErrorKind::Internal,
        };
        Self::new(kind, e.to_string())
    }
}

/// A one-time key exactly as the key directory serves it with a claimed
/// bundle (`GET /v2/devices/{user}/{device}/bundle?claim=1`).
pub struct OneTimeKeyRecord {
    pub batch_id: u32,
    pub kind: OneTimeKeyKind,
    pub count: u16,
    /// Merkle root of the batch (32 bytes).
    pub root: Vec<u8>,
    /// The batch signature (ML-DSA-65).
    pub signature: Vec<u8>,
    pub index: u16,
    pub key_id: u32,
    pub key: Vec<u8>,
    /// Sibling hashes bottom-up, 32 bytes each, concatenated.
    pub path: Vec<u8>,
}

impl OneTimeKeyRecord {
    fn served(&self) -> Result<ServedKey, E2eeError> {
        Ok(ServedKey {
            batch_id: self.batch_id,
            kind: self.kind.code(),
            count: self.count,
            root: self
                .root
                .as_slice()
                .try_into()
                .map_err(|_| E2eeError::new(E2eeErrorKind::BadBundle, "root is not 32 bytes"))?,
            signature: self.signature.clone(),
            index: self.index,
            key_id: self.key_id,
            key: self.key.clone(),
            path: self.path.clone(),
        })
    }
}

/// A peer device's bundle after [`verify_peer_bundle`].
pub struct VerifiedPeer {
    /// The device's ML-DSA-65 signing key: pin it on first use.
    pub signing_key: Vec<u8>,
    /// The device's X25519 identity key.
    pub identity_key: Vec<u8>,
    /// No key was pinned: the caller pins `signing_key` now.
    pub first_use: bool,
    /// The earlier of its signed and last-resort prekeys' expiry.
    pub expires: u64,
}

/// A session started with [`start_session`].
pub struct StartedSession {
    /// Updated SessionRecord blob for that peer device (the new session
    /// active, older ones kept). Secret.
    pub session_record: Vec<u8>,
    /// The peer device's signing key: pin it (unchanged when it was pinned).
    pub signing_key: Vec<u8>,
    pub first_use: bool,
}

/// One recipient device and its sessions.
pub struct RecipientSession {
    pub user: String,
    pub device_id: String,
    /// SessionRecord blob. Secret.
    pub session_record: Vec<u8>,
}

/// Result of [`encrypt_envelope`].
pub struct SealedEnvelope {
    /// The envelope to send (base64 inside `<skylar-enc>`).
    pub envelope: Vec<u8>,
    /// Every recipient's updated SessionRecord: store them all before
    /// sending.
    pub sessions: Vec<RecipientSession>,
}

/// What an envelope says about itself, before decrypting (unauthenticated
/// until [`decrypt_envelope`] succeeds).
pub struct EnvelopeInfo {
    pub sender_user: String,
    pub sender_device: String,
    /// The bare JID the message is addressed to (the peer or the room).
    pub conversation: String,
    pub recipient_count: u32,
    pub for_this_device: bool,
    /// This device's entry carries a session start (handshake).
    pub starts_session: bool,
}

/// Result of [`decrypt_envelope`].
pub struct OpenedEnvelope {
    pub content: Vec<u8>,
    pub sender_user: String,
    pub sender_device: String,
    pub conversation: String,
    /// Updated SessionRecord for the sender device. Secret: store it.
    pub session_record: Vec<u8>,
    /// Updated DeviceKeys blob when the envelope started a session (its
    /// one-time keys are used up): store it. `None` when unchanged.
    pub device_keys: Option<Vec<u8>>,
    /// The envelope started a new session.
    pub new_session: bool,
    /// When a session was started: the sender device's signing key, to pin.
    pub sender_signing_key: Option<Vec<u8>>,
}

/// What a SessionRecord holds.
pub struct SessionRecordInfo {
    pub sessions: u32,
    /// The active session can send.
    pub can_send: bool,
    /// The active session still attaches its handshake (the peer has not
    /// replied yet).
    pub awaiting_reply: bool,
}

fn utf8(bytes: &[u8]) -> Result<String, E2eeError> {
    String::from_utf8(bytes.to_vec()).map_err(|_| E2eeError::new(E2eeErrorKind::Malformed, "id is not UTF-8"))
}

fn open_device(mut device_keys: Vec<u8>) -> Result<Device, E2eeError> {
    let device = Device::decode(&device_keys);
    device_keys.zeroize();
    Ok(device?)
}

fn open_record(mut blob: Vec<u8>) -> Result<SessionRecord, E2eeError> {
    let record = SessionRecord::decode(&blob);
    blob.zeroize();
    Ok(record?)
}

fn seal_record(record: &SessionRecord) -> Result<Vec<u8>, E2eeError> {
    let mut blob = record.encode()?;
    Ok(std::mem::take(&mut *blob))
}

/// Checks a peer device's bundle: it names `user` and `device_id`, is
/// signed by its own key, matches `pinned_signing_key` (if any) and has not
/// expired at `now`.
pub fn verify_peer_bundle(
    bundle: Vec<u8>,
    user: String,
    device_id: String,
    pinned_signing_key: Option<Vec<u8>>,
    now: u64,
) -> Result<VerifiedPeer, E2eeError> {
    let v = verify_bundle(&bundle, user.as_bytes(), device_id.as_bytes(), pinned_signing_key.as_deref(), now)
        .map_err(E2eeError::from_bundle)?;
    Ok(VerifiedPeer {
        expires: v.content.spk_expires.min(v.content.pq_expires),
        signing_key: v.content.signing_key,
        identity_key: v.content.identity_key.to_vec(),
        first_use: v.first_use,
    })
}

/// Starts a session with a peer device from its claimed bundle and
/// one-time keys (each optional). Checks the bundle as
/// [`verify_peer_bundle`] does and the one-time keys against its signing
/// key. The new session becomes the active one in `session_record` (pass
/// the stored record, if any, so older sessions keep decrypting late
/// messages). Does not change the device keys.
#[allow(clippy::too_many_arguments)]
pub fn start_session(
    device_keys: Vec<u8>,
    peer_user: String,
    peer_device: String,
    bundle: Vec<u8>,
    one_time_x25519: Option<OneTimeKeyRecord>,
    one_time_ml_kem: Option<OneTimeKeyRecord>,
    pinned_signing_key: Option<Vec<u8>>,
    session_record: Option<Vec<u8>>,
    now: u64,
) -> Result<StartedSession, E2eeError> {
    let device = open_device(device_keys)?;
    let record = session_record.map(open_record).transpose()?;
    let v = verify_bundle(&bundle, peer_user.as_bytes(), peer_device.as_bytes(), pinned_signing_key.as_deref(), now)
        .map_err(E2eeError::from_bundle)?;
    let otk_x = one_time_x25519.as_ref().map(OneTimeKeyRecord::served).transpose()?;
    let otk_k = one_time_ml_kem.as_ref().map(OneTimeKeyRecord::served).transpose()?;
    let session = Session::initiate(&device, &v.content, otk_x.as_ref(), otk_k.as_ref(), now, &mut OsRandom)
        .map_err(E2eeError::from_bundle)?;
    let record = match record {
        Some(mut r) => {
            r.adopt(session);
            r
        }
        None => SessionRecord::new(session),
    };
    Ok(StartedSession { session_record: seal_record(&record)?, signing_key: v.content.signing_key, first_use: v.first_use })
}

/// Encrypts `content` once for every recipient device (the peer's devices
/// and this account's other devices). `conversation` is the bare JID the
/// message is addressed to. Every recipient needs a session that can send
/// ([`start_session`] first). Returns the envelope and every updated
/// record; on error nothing is returned and the stored records stay valid.
pub fn encrypt_envelope(
    sender_user: String,
    sender_device: String,
    conversation: String,
    mut content: Vec<u8>,
    recipients: Vec<RecipientSession>,
) -> Result<SealedEnvelope, E2eeError> {
    let result = seal_for(&sender_user, &sender_device, &conversation, &content, recipients);
    content.zeroize();
    result
}

fn seal_for(
    sender_user: &str,
    sender_device: &str,
    conversation: &str,
    content: &[u8],
    recipients: Vec<RecipientSession>,
) -> Result<SealedEnvelope, E2eeError> {
    let mut opened = Vec::with_capacity(recipients.len());
    for r in recipients {
        opened.push((r.user, r.device_id, open_record(r.session_record)?));
    }
    let mut list: Vec<Recipient<'_>> = opened
        .iter_mut()
        .map(|(user, device, record)| Recipient { user: user.as_bytes(), device: device.as_bytes(), record })
        .collect();
    let envelope = envelope::seal(
        sender_user.as_bytes(),
        sender_device.as_bytes(),
        conversation.as_bytes(),
        content,
        &mut list,
        &mut OsRandom,
    )?;
    drop(list);
    let sessions = opened
        .iter()
        .map(|(user, device_id, record)| {
            Ok(RecipientSession { user: user.clone(), device_id: device_id.clone(), session_record: seal_record(record)? })
        })
        .collect::<Result<Vec<_>, E2eeError>>()?;
    Ok(SealedEnvelope { envelope, sessions })
}

/// Reads an envelope's routing data without decrypting it. Use it to find
/// the sender device's stored record, and to fetch the sender's bundle when
/// `starts_session` and no record is stored.
pub fn envelope_info(envelope: Vec<u8>, own_user: String, own_device: String) -> Result<EnvelopeInfo, E2eeError> {
    let env = Envelope::decode(&envelope)?;
    let entry = env.recipient(own_user.as_bytes(), own_device.as_bytes());
    Ok(EnvelopeInfo {
        sender_user: utf8(&env.sender_user)?,
        sender_device: utf8(&env.sender_device)?,
        conversation: utf8(&env.conversation)?,
        recipient_count: env.recipients.len() as u32,
        for_this_device: entry.is_some(),
        starts_session: entry.is_some_and(|e| e.handshake.is_some()),
    })
}

/// Decrypts an envelope addressed to this device. `session_record` is the
/// stored record for the sender device, if any. When the envelope starts a
/// session the record can't read, pass the sender device's bundle
/// (`GET /v2/devices/{user}/{device}/bundle?claim=0`) and its pinned
/// signing key, if any; without the bundle the call fails with
/// [`E2eeErrorKind::SenderBundleNeeded`]. The sender's bundle only supplies
/// its long-term keys, so its prekey expiry is not checked here.
pub fn decrypt_envelope(
    device_keys: Vec<u8>,
    envelope: Vec<u8>,
    session_record: Option<Vec<u8>>,
    sender_bundle: Option<Vec<u8>>,
    pinned_signing_key: Option<Vec<u8>>,
    now: u64,
) -> Result<OpenedEnvelope, E2eeError> {
    let mut device = open_device(device_keys)?;
    let record = session_record.map(open_record).transpose()?;
    let env = Envelope::decode(&envelope)?;
    let initiator = match &sender_bundle {
        Some(b) => Some(
            verify_bundle(b, &env.sender_user, &env.sender_device, pinned_signing_key.as_deref(), 0)
                .map_err(E2eeError::from_bundle)?
                .content,
        ),
        None => None,
    };
    let opened = envelope::open(&env, &mut device, record.as_ref(), initiator.as_ref(), now, &mut OsRandom)?;
    let device_keys = if opened.new_session {
        let mut blob = device.encode()?;
        Some(std::mem::take(&mut *blob))
    } else {
        None
    };
    let mut content = opened.content;
    Ok(OpenedEnvelope {
        content: std::mem::take(&mut *content),
        sender_user: utf8(&env.sender_user)?,
        sender_device: utf8(&env.sender_device)?,
        conversation: utf8(&env.conversation)?,
        session_record: seal_record(&opened.record)?,
        device_keys,
        new_session: opened.new_session,
        sender_signing_key: if opened.new_session { initiator.map(|c| c.signing_key) } else { None },
    })
}

/// Decodes a stored SessionRecord and reports what it holds.
pub fn session_record_info(session_record: Vec<u8>) -> Result<SessionRecordInfo, E2eeError> {
    let record = open_record(session_record)?;
    Ok(SessionRecordInfo {
        sessions: record.sessions().len() as u32,
        can_send: record.active().can_send(),
        awaiting_reply: record.active().pending_handshake().is_some(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use skylar_core::v2::device::{PREKEY_LIFETIME, PREKEY_ROTATION};
    use skylar_core::v2::keys::verify_served_key;

    const NOW: u64 = 1_800_000_000;

    fn new_device() -> CreatedDevice {
        create_device("alice@localhost".into(), "dev-1".into(), NOW).unwrap()
    }

    #[test]
    fn creates_a_device_with_a_valid_bundle() {
        let created = new_device();
        assert_eq!(created.bundle_expires, NOW + PREKEY_LIFETIME);
        let verified = verify_bundle(&created.bundle, b"alice@localhost", b"dev-1", None, NOW).unwrap();
        assert!(verified.first_use);

        let device = Device::decode(&created.device_keys).unwrap();
        assert_eq!(device.user(), b"alice@localhost");
        assert_eq!(device.device_id(), b"dev-1");

        let again = device_bundle(created.device_keys.clone()).unwrap();
        assert_eq!(again.bundle, created.bundle);
        assert_eq!(again.expires, created.bundle_expires);
    }

    #[test]
    fn one_time_keys_verify_against_the_bundle_signing_key() {
        let created = new_device();
        let signing_key = verify_bundle(&created.bundle, b"alice@localhost", b"dev-1", None, NOW)
            .unwrap()
            .content
            .signing_key;

        let mut blob = created.device_keys;
        for (kind, code, key_len) in [
            (OneTimeKeyKind::X25519, KIND_X25519, 32),
            (OneTimeKeyKind::MlKem768, KIND_MLKEM768, 1184),
        ] {
            let made = new_one_time_keys(blob, kind, 3).unwrap();
            blob = made.device_keys;
            let batch = made.batch;
            assert_eq!((batch.kind, batch.count, batch.keys.len()), (kind, 3, 3));
            assert_eq!(batch.root.len(), 32);
            for (i, k) in batch.keys.iter().enumerate() {
                assert_eq!(k.index as usize, i);
                assert_eq!(k.key.len(), key_len);
                let served = ServedKey {
                    batch_id: batch.batch_id,
                    kind: code,
                    count: batch.count,
                    root: batch.root.clone().try_into().unwrap(),
                    signature: batch.signature.clone(),
                    index: k.index,
                    key_id: k.key_id,
                    key: k.key.clone(),
                    path: k.path.clone(),
                };
                verify_served_key(&served, code, &signing_key).unwrap();
            }
        }
        assert_eq!(Device::decode(&blob).unwrap().one_time_counts(), (3, 3));
        // The bundle is unchanged by one-time keys.
        assert_eq!(device_bundle(blob).unwrap().bundle, created.bundle);
    }

    #[test]
    fn batch_ids_and_key_ids_advance() {
        let created = new_device();
        let a = new_one_time_keys(created.device_keys, OneTimeKeyKind::X25519, 2).unwrap();
        let b = new_one_time_keys(a.device_keys, OneTimeKeyKind::X25519, 2).unwrap();
        assert_ne!(a.batch.batch_id, b.batch.batch_id);
        assert!(b.batch.keys[0].key_id > a.batch.keys[1].key_id);
    }

    #[test]
    fn maintain_rotates_only_when_due() {
        let created = new_device();
        let same = maintain_device(created.device_keys, NOW + 60).unwrap();
        assert!(!same.bundle_changed);
        assert_eq!(device_bundle(same.device_keys.clone()).unwrap().bundle, created.bundle);

        let later = NOW + PREKEY_ROTATION;
        let rotated = maintain_device(same.device_keys, later).unwrap();
        assert!(rotated.bundle_changed);
        let bundle = device_bundle(rotated.device_keys).unwrap();
        assert_ne!(bundle.bundle, created.bundle);
        assert_eq!(bundle.expires, later + PREKEY_LIFETIME);
        verify_bundle(&bundle.bundle, b"alice@localhost", b"dev-1", None, later).unwrap();
    }

    #[test]
    fn rejects_bad_input() {
        assert!(create_device(String::new(), "dev-1".into(), NOW).is_err());
        assert!(create_device("alice@localhost".into(), String::new(), NOW).is_err());
        assert!(device_bundle(vec![1, 2, 3]).is_err());
        assert!(maintain_device(Vec::new(), NOW).is_err());
        let created = new_device();
        assert!(new_one_time_keys(created.device_keys.clone(), OneTimeKeyKind::X25519, 0).is_err());
        assert!(new_one_time_keys(created.device_keys, OneTimeKeyKind::X25519, 1001).is_err());
    }

    // --- Sessions and envelopes, through the bridge functions only ---

    /// A device as the app holds it: its blobs, keyed records and pins, plus
    /// what the key directory has for it.
    struct App {
        user: String,
        device_id: String,
        device_keys: Vec<u8>,
        bundle: Vec<u8>,
        one_time: Vec<(OneTimeKeyRecord, OneTimeKeyRecord)>,
        records: std::collections::HashMap<(String, String), Vec<u8>>,
        pins: std::collections::HashMap<(String, String), Vec<u8>>,
    }

    fn record_of(batch: &OneTimeKeyBatch, k: &OneTimeKeyUpload) -> OneTimeKeyRecord {
        OneTimeKeyRecord {
            batch_id: batch.batch_id,
            kind: batch.kind,
            count: batch.count,
            root: batch.root.clone(),
            signature: batch.signature.clone(),
            index: k.index,
            key_id: k.key_id,
            key: k.key.clone(),
            path: k.path.clone(),
        }
    }

    impl App {
        fn new(user: &str, device_id: &str) -> App {
            let created = create_device(user.into(), device_id.into(), NOW).unwrap();
            let x = new_one_time_keys(created.device_keys, OneTimeKeyKind::X25519, 2).unwrap();
            let k = new_one_time_keys(x.device_keys, OneTimeKeyKind::MlKem768, 2).unwrap();
            let one_time = x
                .batch
                .keys
                .iter()
                .zip(&k.batch.keys)
                .map(|(a, b)| (record_of(&x.batch, a), record_of(&k.batch, b)))
                .collect();
            App {
                user: user.into(),
                device_id: device_id.into(),
                device_keys: k.device_keys,
                bundle: created.bundle,
                one_time,
                records: Default::default(),
                pins: Default::default(),
            }
        }

        fn key(&self) -> (String, String) {
            (self.user.clone(), self.device_id.clone())
        }

        fn start(&mut self, peer: &mut App) -> Result<StartedSession, E2eeError> {
            let (otk_x, otk_k) = peer.one_time.pop().map(|(a, b)| (Some(a), Some(b))).unwrap_or((None, None));
            let started = start_session(
                self.device_keys.clone(),
                peer.user.clone(),
                peer.device_id.clone(),
                peer.bundle.clone(),
                otk_x,
                otk_k,
                self.pins.get(&peer.key()).cloned(),
                self.records.get(&peer.key()).cloned(),
                NOW,
            )?;
            self.records.insert(peer.key(), started.session_record.clone());
            self.pins.insert(peer.key(), started.signing_key.clone());
            Ok(started)
        }

        fn encrypt(&mut self, conversation: &str, text: &str, to: &[&App]) -> Vec<u8> {
            let recipients = to
                .iter()
                .map(|p| RecipientSession {
                    user: p.user.clone(),
                    device_id: p.device_id.clone(),
                    session_record: self.records[&p.key()].clone(),
                })
                .collect();
            let sealed = encrypt_envelope(
                self.user.clone(),
                self.device_id.clone(),
                conversation.into(),
                text.as_bytes().to_vec(),
                recipients,
            )
            .unwrap();
            assert_eq!(sealed.sessions.len(), to.len());
            for s in sealed.sessions {
                self.records.insert((s.user, s.device_id), s.session_record);
            }
            sealed.envelope
        }

        /// Decrypts as the app would: look up the record, and fetch the
        /// sender's bundle only when asked to.
        fn decrypt(&mut self, envelope: &[u8], directory: &[&App]) -> Result<(String, bool), E2eeError> {
            let info = envelope_info(envelope.to_vec(), self.user.clone(), self.device_id.clone())?;
            let sender = (info.sender_user.clone(), info.sender_device.clone());
            let attempt = |bundle: Option<Vec<u8>>| {
                decrypt_envelope(
                    self.device_keys.clone(),
                    envelope.to_vec(),
                    self.records.get(&sender).cloned(),
                    bundle,
                    self.pins.get(&sender).cloned(),
                    NOW,
                )
            };
            let opened = match attempt(None) {
                Err(e) if e.kind == E2eeErrorKind::SenderBundleNeeded => {
                    let bundle = directory.iter().find(|a| a.key() == sender).map(|a| a.bundle.clone());
                    attempt(bundle)?
                }
                other => other?,
            };
            assert_eq!((opened.sender_user.clone(), opened.sender_device.clone()), sender);
            if let Some(keys) = opened.device_keys {
                self.device_keys = keys;
            }
            if let Some(pin) = opened.sender_signing_key {
                self.pins.insert(sender.clone(), pin);
            }
            self.records.insert(sender, opened.session_record);
            Ok((String::from_utf8(opened.content).unwrap(), opened.new_session))
        }
    }

    #[test]
    fn three_devices_talk_through_the_bridge() {
        let mut alice = App::new("alice@localhost", "desktop");
        let mut alice2 = App::new("alice@localhost", "laptop");
        let mut bob = App::new("bob@localhost", "desktop");

        let started = alice.start(&mut bob).unwrap();
        assert!(started.first_use);
        alice.start(&mut alice2).unwrap();
        let info = session_record_info(alice.records[&bob.key()].clone()).unwrap();
        assert_eq!((info.sessions, info.can_send, info.awaiting_reply), (1, true, true));

        let first = alice.encrypt("bob@localhost", "hi bob", &[&bob, &alice2]);
        let info = envelope_info(first.clone(), "bob@localhost".into(), "desktop".into()).unwrap();
        assert_eq!(info.conversation, "bob@localhost");
        assert_eq!(info.recipient_count, 2);
        assert!(info.for_this_device && info.starts_session);

        // Without the sender's bundle nothing happens.
        let err = decrypt_envelope(bob.device_keys.clone(), first.clone(), None, None, None, NOW).err().unwrap();
        assert_eq!(err.kind, E2eeErrorKind::SenderBundleNeeded);

        let directory_keys = bob.device_keys.clone();
        assert_eq!(bob.decrypt(&first, &[&alice]).unwrap(), ("hi bob".into(), true));
        assert_ne!(bob.device_keys, directory_keys, "one-time keys used up");
        assert_eq!(alice2.decrypt(&first, &[&alice]).unwrap(), ("hi bob".into(), true));

        // Bob replies; he has no session with Alice's laptop yet.
        bob.start(&mut alice2).unwrap();
        let reply = bob.encrypt("alice@localhost", "hi alice", &[&alice, &alice2]);
        assert_eq!(alice.decrypt(&reply, &[&bob]).unwrap(), ("hi alice".into(), false));
        assert_eq!(alice2.decrypt(&reply, &[&bob]).unwrap(), ("hi alice".into(), true));
        let info = session_record_info(alice.records[&bob.key()].clone()).unwrap();
        assert!(!info.awaiting_reply);

        // A replay, a flipped byte and a stranger are refused.
        assert_eq!(alice.decrypt(&reply, &[&bob]).err().unwrap().kind, E2eeErrorKind::Duplicate);
        let mut bad = alice.encrypt("bob@localhost", "tampered", &[&bob]);
        let n = bad.len();
        bad[n - 20] ^= 1;
        assert_eq!(bob.decrypt(&bad, &[&alice]).err().unwrap().kind, E2eeErrorKind::Undecryptable);
        let mut carol = App::new("carol@localhost", "desktop");
        assert_eq!(carol.decrypt(&first, &[&alice]).err().unwrap().kind, E2eeErrorKind::NotForThisDevice);

        // The next message still opens after the refused one.
        let next = alice.encrypt("bob@localhost", "still fine", &[&bob]);
        assert_eq!(bob.decrypt(&next, &[&alice]).unwrap().0, "still fine");
    }

    #[test]
    fn a_changed_signing_key_is_reported() {
        let mut alice = App::new("alice@localhost", "desktop");
        let mut bob = App::new("bob@localhost", "desktop");
        alice.start(&mut bob).unwrap();
        let mut reinstalled = App::new("bob@localhost", "desktop");
        let err = alice.start(&mut reinstalled).err().unwrap();
        assert_eq!(err.kind, E2eeErrorKind::SafetyNumberChanged);
        let err = verify_peer_bundle(
            reinstalled.bundle.clone(),
            "bob@localhost".into(),
            "desktop".into(),
            alice.pins.get(&bob.key()).cloned(),
            NOW,
        )
        .err()
        .unwrap();
        assert_eq!(err.kind, E2eeErrorKind::SafetyNumberChanged);
        assert!(!err.to_string().is_empty());

        // The reinstalled phone writes first: refused until Alice accepts it.
        reinstalled.start(&mut alice).unwrap();
        let hello = reinstalled.encrypt("alice@localhost", "new keys", &[&alice]);
        assert_eq!(alice.decrypt(&hello, &[&reinstalled]).err().unwrap().kind, E2eeErrorKind::SafetyNumberChanged);
        alice.pins.remove(&bob.key());
        assert_eq!(alice.decrypt(&hello, &[&reinstalled]).unwrap(), ("new keys".into(), true));
    }

    #[test]
    fn bad_session_input_is_refused() {
        let mut alice = App::new("alice@localhost", "desktop");
        let mut bob = App::new("bob@localhost", "desktop");
        let err = start_session(
            alice.device_keys.clone(),
            "mallory@localhost".into(),
            "desktop".into(),
            bob.bundle.clone(),
            None,
            None,
            None,
            None,
            NOW,
        )
        .err()
        .unwrap();
        assert_eq!(err.kind, E2eeErrorKind::WrongIdentity);
        let mut bundle = bob.bundle.clone();
        let n = bundle.len();
        bundle[n - 5] ^= 1;
        let err = verify_peer_bundle(bundle, "bob@localhost".into(), "desktop".into(), None, NOW).err().unwrap();
        assert_eq!(err.kind, E2eeErrorKind::BadBundle);
        assert_eq!(session_record_info(vec![1, 2]).err().unwrap().kind, E2eeErrorKind::Malformed);
        assert_eq!(envelope_info(vec![], "a".into(), "b".into()).err().unwrap().kind, E2eeErrorKind::Malformed);

        // A record for the wrong device, no recipients, oversized content.
        alice.start(&mut bob).unwrap();
        let rec = alice.records[&bob.key()].clone();
        let seal = |device: &str, content: Vec<u8>| {
            encrypt_envelope(
                "alice@localhost".into(),
                "desktop".into(),
                "bob@localhost".into(),
                content,
                vec![RecipientSession { user: "bob@localhost".into(), device_id: device.into(), session_record: rec.clone() }],
            )
        };
        assert_eq!(seal("phone", b"x".to_vec()).err().unwrap().kind, E2eeErrorKind::WrongIdentity);
        assert_eq!(seal("desktop", vec![0; 300_000]).err().unwrap().kind, E2eeErrorKind::InvalidInput);
        let none = encrypt_envelope("alice@localhost".into(), "desktop".into(), "bob@localhost".into(), vec![1], vec![]);
        assert_eq!(none.err().unwrap().kind, E2eeErrorKind::InvalidInput);
    }
}
