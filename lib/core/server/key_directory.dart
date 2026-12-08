import 'dart:typed_data';

import '../../features/e2ee/data/device_keys.dart'
    show OneTimeKeyBatch, OneTimeKeyKind, OneTimeKeyKindName;

/// The key directory (KEYDIR_API_V2.md, section 3), as one signed-in device
/// sees it. Publishing and uploading work only for this device's own
/// entries; reads work for any user.
///
/// The server does no cryptography and is not trusted: whoever uses
/// [fetchBundle] must verify what it returns (bundle signature, Merkle
/// paths, batch signatures, expiry) before using any key.
abstract interface class KeyDirectory {
  /// `PUT /v2/devices/{user}/{device}/bundle`. Replaces the device's bundle.
  Future<KeyPoolRemaining> publishBundle({
    required String user,
    required String deviceId,
    required Uint8List bundle,
    required DateTime expiresAt,
  });

  /// `POST /v2/devices/{user}/{device}/prekey-batches`.
  Future<KeyPoolRemaining> uploadBatch({
    required String user,
    required String deviceId,
    required OneTimeKeyBatch batch,
  });

  /// `GET /v2/users/{user}/devices`: ids of the user's devices that have a
  /// bundle.
  Future<List<String>> deviceIds(String user);

  /// `GET /v2/devices/{user}/{device}/bundle?claim=1|0`. With [claim] the
  /// server hands out (and deletes) one one-time key of each kind; without
  /// it only the bundle. Throws a `ServerRequestException` with status 404
  /// when the device has no bundle.
  Future<FetchedBundle> fetchBundle({
    required String user,
    required String deviceId,
    bool claim = true,
  });

  /// `GET /v2/devices/{user}/{device}/self` (section 3.4): how many
  /// one-time keys of each kind the server still holds for this device.
  /// Throws a `ServerRequestException` with status 404 when the device has
  /// neither a bundle nor any batch.
  Future<KeyPoolRemaining> ownStatus({
    required String user,
    required String deviceId,
  });

  /// `DELETE /v2/devices/{user}/{device}`: removes this device's bundle and
  /// one-time keys.
  Future<void> deleteDevice({required String user, required String deviceId});
}

/// How many one-time keys of each kind the server still holds.
class KeyPoolRemaining {
  const KeyPoolRemaining({required this.x25519, required this.mlKem768});

  final int x25519;
  final int mlKem768;

  factory KeyPoolRemaining.fromJson(Object? json) {
    final map = json is Map<String, dynamic> ? json : const {};
    return KeyPoolRemaining(
      x25519: (map['x25519'] as num?)?.toInt() ?? 0,
      mlKem768: (map['mlKem768'] as num?)?.toInt() ?? 0,
    );
  }
}

/// One served one-time key record, exactly as the owner uploaded it.
class OneTimeKeyRecord {
  const OneTimeKeyRecord({
    required this.batchId,
    required this.kind,
    required this.count,
    required this.root,
    required this.signature,
    required this.index,
    required this.keyId,
    required this.key,
    required this.path,
  });

  final int batchId;
  final OneTimeKeyKind kind;
  final int count;
  final Uint8List root;
  final Uint8List signature;
  final int index;
  final int keyId;
  final Uint8List key;
  final Uint8List path;
}

/// A peer device's bundle, with one claimed one-time key of each kind when
/// the server had one to give.
class FetchedBundle {
  const FetchedBundle({
    required this.bundle,
    required this.oneTimeX25519,
    required this.oneTimeMlKem768,
    required this.remaining,
  });

  final Uint8List bundle;
  final OneTimeKeyRecord? oneTimeX25519;
  final OneTimeKeyRecord? oneTimeMlKem768;
  final KeyPoolRemaining remaining;
}

/// The key directory's name for [kind], and back.
OneTimeKeyKind? oneTimeKeyKindOf(String wireName) {
  for (final kind in OneTimeKeyKind.values) {
    if (kind.wireName == wireName) return kind;
  }
  return null;
}
