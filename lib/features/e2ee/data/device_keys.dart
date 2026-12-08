import 'dart:typed_data';

import '../../../src/rust/api/e2ee.dart' as rust;
import '../../../src/rust/api/e2ee.dart' show OneTimeKeyBatch, OneTimeKeyKind;

export '../../../src/rust/api/e2ee.dart'
    show OneTimeKeyBatch, OneTimeKeyKind, OneTimeKeyUpload;

/// This device's end-to-end encryption keys, made and maintained by the
/// Rust encryption core (rust/skylar_core through rust/skylar_bridge).
///
/// State is the DeviceKeys blob: it holds every private key of this device.
/// Keep it only in protected storage, replace it with the updated blob each
/// call returns (before uploading anything), and [wipe] copies you no
/// longer need. Nothing here stores or uploads; callers do.
///
/// [RustDeviceKeys] is the real implementation; tests substitute a fake.
abstract interface class DeviceKeys {
  /// Creates this device's keys and first bundle. [user] is the account the
  /// bundle names, [deviceId] this device's id (its XMPP resource).
  Future<CreatedDeviceKeys> create({
    required String user,
    required String deviceId,
    DateTime? now,
  });

  /// The newest bundle and when it expires. Does not change [deviceKeys].
  Future<DeviceBundle> bundle(Uint8List deviceKeys);

  /// Makes [count] one-time keys of [kind] (1 to 1000 per batch, at most
  /// 2000 held per kind). Store the returned blob, then upload the batch.
  Future<NewOneTimeKeys> newOneTimeKeys(
    Uint8List deviceKeys, {
    required OneTimeKeyKind kind,
    required int count,
  });

  /// Rotates prekeys and sealed-sender keys when due. Call at start-up and
  /// about daily; when [MaintainedDeviceKeys.bundleChanged], upload
  /// [bundle] again.
  Future<MaintainedDeviceKeys> maintain(Uint8List deviceKeys, {DateTime? now});
}

/// Overwrites a secret buffer with zeros.
void wipe(Uint8List secret) => secret.fillRange(0, secret.length, 0);

class CreatedDeviceKeys {
  const CreatedDeviceKeys({
    required this.deviceKeys,
    required this.bundle,
    required this.bundleExpires,
  });

  /// DeviceKeys blob. Secret.
  final Uint8List deviceKeys;

  /// Signed bundle for the key directory.
  final Uint8List bundle;

  /// The earlier of the signed prekey's and last-resort prekey's expiry.
  final DateTime bundleExpires;
}

class DeviceBundle {
  const DeviceBundle({required this.bundle, required this.expires});

  final Uint8List bundle;
  final DateTime expires;
}

class NewOneTimeKeys {
  const NewOneTimeKeys({required this.deviceKeys, required this.batch});

  /// Updated DeviceKeys blob holding the batch's private keys. Secret.
  final Uint8List deviceKeys;

  /// Public part for the key directory.
  final OneTimeKeyBatch batch;
}

class MaintainedDeviceKeys {
  const MaintainedDeviceKeys({
    required this.deviceKeys,
    required this.bundleChanged,
  });

  /// Updated DeviceKeys blob. Secret.
  final Uint8List deviceKeys;
  final bool bundleChanged;
}

/// How the key directory names each kind.
extension OneTimeKeyKindName on OneTimeKeyKind {
  String get wireName => switch (this) {
    OneTimeKeyKind.x25519 => 'x25519',
    OneTimeKeyKind.mlKem768 => 'ml-kem-768',
  };
}

class RustDeviceKeys implements DeviceKeys {
  const RustDeviceKeys();

  static BigInt _seconds(DateTime? time) => BigInt.from(
    (time ?? DateTime.now()).toUtc().millisecondsSinceEpoch ~/ 1000,
  );

  static DateTime _time(BigInt seconds) =>
      DateTime.fromMillisecondsSinceEpoch(seconds.toInt() * 1000, isUtc: true);

  @override
  Future<CreatedDeviceKeys> create({
    required String user,
    required String deviceId,
    DateTime? now,
  }) async {
    final r = await rust.createDevice(
      user: user,
      deviceId: deviceId,
      now: _seconds(now),
    );
    return CreatedDeviceKeys(
      deviceKeys: r.deviceKeys,
      bundle: r.bundle,
      bundleExpires: _time(r.bundleExpires),
    );
  }

  @override
  Future<DeviceBundle> bundle(Uint8List deviceKeys) async {
    final r = await rust.deviceBundle(deviceKeys: deviceKeys);
    return DeviceBundle(bundle: r.bundle, expires: _time(r.expires));
  }

  @override
  Future<NewOneTimeKeys> newOneTimeKeys(
    Uint8List deviceKeys, {
    required OneTimeKeyKind kind,
    required int count,
  }) async {
    final r = await rust.newOneTimeKeys(
      deviceKeys: deviceKeys,
      kind: kind,
      count: count,
    );
    return NewOneTimeKeys(deviceKeys: r.deviceKeys, batch: r.batch);
  }

  @override
  Future<MaintainedDeviceKeys> maintain(
    Uint8List deviceKeys, {
    DateTime? now,
  }) async {
    final r = await rust.maintainDevice(
      deviceKeys: deviceKeys,
      now: _seconds(now),
    );
    return MaintainedDeviceKeys(
      deviceKeys: r.deviceKeys,
      bundleChanged: r.bundleChanged,
    );
  }
}
