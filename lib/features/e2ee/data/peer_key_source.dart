import 'dart:typed_data';

import '../../../src/rust/api/e2ee.dart' show OneTimeKeyRecord;

export '../../../src/rust/api/e2ee.dart' show OneTimeKeyKind, OneTimeKeyRecord;

/// One device of one account: a bare JID and a device id (its XMPP
/// resource).
class DeviceAddress implements Comparable<DeviceAddress> {
  const DeviceAddress(this.user, this.device);

  final String user;
  final String device;

  @override
  bool operator ==(Object other) =>
      other is DeviceAddress && other.user == user && other.device == device;

  @override
  int get hashCode => Object.hash(user, device);

  @override
  int compareTo(DeviceAddress other) {
    final byUser = user.compareTo(other.user);
    return byUser != 0 ? byUser : device.compareTo(other.device);
  }

  @override
  String toString() => '$user/$device';
}

/// A peer device's keys as the key directory serves them
/// (`GET /v2/devices/{user}/{device}/bundle`, KEYDIR_API_V2 section 3.3).
/// Bytes are the decoded base64 values, passed to the core unchanged; the
/// core checks every signature, so the directory is not trusted.
class PeerBundle {
  const PeerBundle({
    required this.bundle,
    this.oneTimeX25519,
    this.oneTimeMlKem768,
  });

  /// The signed Bundle blob.
  final Uint8List bundle;

  /// One-time keys claimed with the bundle (`claim=1`); `null` when the
  /// pool was empty or nothing was claimed.
  final OneTimeKeyRecord? oneTimeX25519;
  final OneTimeKeyRecord? oneTimeMlKem768;
}

/// Where the end-to-end layer gets other devices' public keys: the key
/// directory (keydir v2). The account/keydir client implements it; tests
/// use an in-memory fake.
abstract interface class PeerKeySource {
  /// The device ids of [user] that have a bundle
  /// (`GET /v2/users/{user}/devices`). Empty when the user has none.
  Future<List<String>> listDevices(String user);

  /// The bundle of one device, or `null` when it has none (404).
  ///
  /// With [claim] (starting a session) the directory hands out and deletes
  /// one one-time key of each kind with it (`claim=1`). Without (`claim=0`,
  /// only to check the sender of an incoming session) nothing is consumed.
  Future<PeerBundle?> fetchBundle(
    String user,
    String device, {
    required bool claim,
  });
}
