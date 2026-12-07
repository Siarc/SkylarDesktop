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

use skylar_core::rng::OsRandom;
use skylar_core::v2::encoding::{decode, BlobType};
use skylar_core::v2::{BundleContent, Device, KIND_MLKEM768, KIND_X25519};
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

#[cfg(test)]
mod tests {
    use super::*;
    use skylar_core::v2::device::{PREKEY_LIFETIME, PREKEY_ROTATION};
    use skylar_core::v2::keys::{verify_served_key, ServedKey};
    use skylar_core::v2::verify_bundle;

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
}
