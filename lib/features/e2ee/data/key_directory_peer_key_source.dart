import '../../../core/server/key_directory.dart' as keydir;
import '../../../core/server/server_errors.dart';
import 'peer_key_source.dart';

/// [PeerKeySource] over the Skylar server's key directory (keydir v2).
///
/// Passes the served values through unchanged: the Rust core checks every
/// signature and Merkle path, so nothing here is trusted.
class KeyDirectoryPeerKeySource implements PeerKeySource {
  const KeyDirectoryPeerKeySource(this._directory);

  final keydir.KeyDirectory _directory;

  @override
  Future<List<String>> listDevices(String user) => _directory.deviceIds(user);

  @override
  Future<PeerBundle?> fetchBundle(
    String user,
    String device, {
    required bool claim,
  }) async {
    final keydir.FetchedBundle fetched;
    try {
      fetched = await _directory.fetchBundle(
        user: user,
        deviceId: device,
        claim: claim,
      );
    } on ServerRequestException catch (e) {
      if (e.status == 404) return null;
      rethrow;
    }
    return PeerBundle(
      bundle: fetched.bundle,
      oneTimeX25519: _record(fetched.oneTimeX25519),
      oneTimeMlKem768: _record(fetched.oneTimeMlKem768),
    );
  }

  static OneTimeKeyRecord? _record(keydir.OneTimeKeyRecord? r) => r == null
      ? null
      : OneTimeKeyRecord(
          batchId: r.batchId,
          kind: r.kind,
          count: r.count,
          root: r.root,
          signature: r.signature,
          index: r.index,
          keyId: r.keyId,
          key: r.key,
          path: r.path,
        );
}
