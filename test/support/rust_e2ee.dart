// The real Rust core for unit tests, and an in-memory key directory.
//
// Needs a library cargo built:
//
//   (cd rust/skylar_bridge && cargo build)
//
// Tests skip themselves when none is there or it does not match the
// generated bindings (rebuild it after `flutter_rust_bridge_codegen
// generate`).
import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:skylar_desktop/features/e2ee/application/e2ee_service.dart';
import 'package:skylar_desktop/features/e2ee/data/device_keys.dart';
import 'package:skylar_desktop/features/e2ee/data/peer_key_source.dart';
import 'package:skylar_desktop/src/rust/frb_generated.dart';

bool _loaded = false;

String? _nativeLibrary() {
  final name = Platform.isMacOS
      ? 'libskylar_bridge.dylib'
      : Platform.isWindows
      ? 'skylar_bridge.dll'
      : 'libskylar_bridge.so';
  final built = [
    for (final profile in ['release', 'debug'])
      File('rust/skylar_bridge/target/$profile/$name'),
  ].where((f) => f.existsSync()).toList();
  if (built.isEmpty) return null;
  built.sort((a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()));
  return built.first.absolute.path;
}

/// Loads the native library once; returns why the tests must skip, or
/// null.
Future<String?> loadRustOrSkipReason() async {
  if (_loaded) return null;
  final path = _nativeLibrary();
  if (path == null) {
    return 'no native library; run cargo build in rust/skylar_bridge';
  }
  try {
    await RustLib.init(externalLibrary: ExternalLibrary.open(path));
    _loaded = true;
    return null;
  } catch (e) {
    return 'cannot load $path (rebuild it with cargo build): $e';
  }
}

/// The key directory, in memory: bundles and one-time keys served once.
class FakeKeyDirectory implements PeerKeySource {
  final bundles = <DeviceAddress, Uint8List>{};
  final x25519 = <DeviceAddress, List<OneTimeKeyRecord>>{};
  final mlKem = <DeviceAddress, List<OneTimeKeyRecord>>{};
  int claims = 0;

  static OneTimeKeyRecord _record(OneTimeKeyBatch b, OneTimeKeyUpload k) =>
      OneTimeKeyRecord(
        batchId: b.batchId,
        kind: b.kind,
        count: b.count,
        root: b.root,
        signature: b.signature,
        index: k.index,
        keyId: k.keyId,
        key: k.key,
        path: k.path,
      );

  /// Creates [service]'s device keys and publishes them with two one-time
  /// keys of each kind, as the sign-in flow will.
  Future<void> publish(E2eeService service) async {
    const keys = RustDeviceKeys();
    final created = await service.createDeviceKeys();
    final address = service.self;
    bundles[address] = created.bundle;
    for (final kind in OneTimeKeyKind.values) {
      final batch = await service.updateDeviceKeys((current) async {
        final made = await keys.newOneTimeKeys(current, kind: kind, count: 2);
        return (made.deviceKeys, made.batch);
      });
      (kind == OneTimeKeyKind.x25519 ? x25519 : mlKem)[address] = [
        for (final k in batch.keys) _record(batch, k),
      ];
    }
  }

  @override
  Future<List<String>> listDevices(String user) async => [
    for (final a in bundles.keys)
      if (a.user == user) a.device,
  ]..sort();

  @override
  Future<PeerBundle?> fetchBundle(
    String user,
    String device, {
    required bool claim,
  }) async {
    final address = DeviceAddress(user, device);
    final bundle = bundles[address];
    if (bundle == null) return null;
    if (!claim) return PeerBundle(bundle: bundle);
    claims++;
    OneTimeKeyRecord? take(List<OneTimeKeyRecord>? list) =>
        list == null || list.isEmpty ? null : list.removeLast();
    return PeerBundle(
      bundle: bundle,
      oneTimeX25519: take(x25519[address]),
      oneTimeMlKem768: take(mlKem[address]),
    );
  }
}
