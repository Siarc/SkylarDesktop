import 'dart:async';

import '../../../core/server/key_directory.dart';
import '../data/device_keys.dart';
import 'e2ee_service.dart';

/// Keeps this device's keys in the key directory: publishes them when the
/// device signs in, rotates them, and refills the one-time key pools.
///
/// Every change to the DeviceKeys blob goes through [E2eeService] (its only
/// owner); this class only decides when, and uploads the public halves.
/// The new blob is always stored before anything made from it is uploaded.
class DeviceKeyMaintainer {
  DeviceKeyMaintainer({
    required this.service,
    required this._directory,
    this._keys = const RustDeviceKeys(),
    DateTime Function()? clock,
    void Function(String message)? log,
  }) : _clock = clock ?? DateTime.now,
       _log = log ?? _ignore {
    _used = service.oneTimeKeysUsed.listen((_) => refillSoon());
  }

  /// One-time keys uploaded per batch.
  static const batchSize = 100;

  /// A pool on the server below this gets a new batch (KEYDIR_API_V2 3.4).
  static const refillBelow = 20;

  final E2eeService service;
  final KeyDirectory _directory;
  final DeviceKeys _keys;
  final DateTime Function() _clock;
  final void Function(String message) _log;
  late final StreamSubscription<void> _used;

  Future<void>? _refilling;
  bool _refillAgain = false;

  static void _ignore(String _) {}

  String get _user => service.ownUser;
  String get _device => service.ownDevice;

  /// Creates this device's keys and publishes the bundle and one batch of
  /// one-time keys of each kind. Run once when the device signs in.
  Future<void> setUpNewDevice() async {
    // A device id that signed in before may still have entries (its
    // session expired without signing out): fresh keys replace them, and
    // their batch and key ids would clash with the old ones.
    await _directory.deleteDevice(user: _user, deviceId: _device);
    final created = await service.createDeviceKeys(deviceKeys: _keys);
    await _directory.publishBundle(
      user: _user,
      deviceId: _device,
      bundle: created.bundle,
      expiresAt: created.bundleExpires,
    );
    for (final kind in OneTimeKeyKind.values) {
      await uploadBatch(kind);
    }
  }

  /// Makes [batchSize] one-time keys of [kind], stores them, then uploads
  /// the batch. Returns the server's pool counts after the upload.
  Future<KeyPoolRemaining> uploadBatch(OneTimeKeyKind kind) async {
    final batch = await service.updateDeviceKeys((current) async {
      final made = await _keys.newOneTimeKeys(
        current,
        kind: kind,
        count: batchSize,
      );
      return (made.deviceKeys, made.batch);
    });
    return _directory.uploadBatch(user: _user, deviceId: _device, batch: batch);
  }

  /// Start-up (and periodic) maintenance: rotates prekeys when due,
  /// republishes the bundle when it changed, and refills the pools.
  Future<void> maintain() async {
    final bundle = await service.updateDeviceKeys((current) async {
      final m = await _keys.maintain(current, now: _clock());
      return (
        m.deviceKeys,
        m.bundleChanged ? await _keys.bundle(m.deviceKeys) : null,
      );
    });
    if (bundle != null) {
      await _directory.publishBundle(
        user: _user,
        deviceId: _device,
        bundle: bundle.bundle,
        expiresAt: bundle.expires,
      );
    }
    await refill();
  }

  /// Uploads a batch of each kind whose pool on the server is below
  /// [refillBelow]. Returns the kinds it refilled.
  Future<List<OneTimeKeyKind>> refill() async {
    final remaining = await _directory.ownStatus(
      user: _user,
      deviceId: _device,
    );
    final refilled = <OneTimeKeyKind>[];
    for (final kind in OneTimeKeyKind.values) {
      final count = switch (kind) {
        OneTimeKeyKind.x25519 => remaining.x25519,
        OneTimeKeyKind.mlKem768 => remaining.mlKem768,
      };
      if (count < refillBelow) {
        await uploadBatch(kind);
        refilled.add(kind);
      }
    }
    if (refilled.isNotEmpty) {
      _log('Uploaded one-time keys: ${refilled.map((k) => k.wireName)}');
    }
    return refilled;
  }

  /// Runs [refill] in the background (after a decrypt used one-time keys).
  /// Calls while one runs are folded into one more run afterwards. The
  /// returned future completes when no refill is pending.
  Future<void> refillSoon() {
    if (_refilling case final running?) {
      _refillAgain = true;
      return running;
    }
    return _refilling = () async {
      try {
        do {
          _refillAgain = false;
          try {
            await refill();
          } catch (e) {
            _log('One-time key refill failed: $e');
          }
        } while (_refillAgain);
      } finally {
        _refilling = null;
      }
    }();
  }

  /// Completes when no background refill is running.
  Future<void> get settled => _refilling ?? Future.value();

  /// Stops listening to the service. Call on sign-out.
  void dispose() => unawaited(_used.cancel());
}
