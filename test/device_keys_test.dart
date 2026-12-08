// Runs the real Rust encryption core through the bridge. `flutter test` does
// not build native code, so this uses a library cargo built:
//
//   (cd rust/skylar_bridge && cargo build --release)   # or plain cargo build
//
// and skips itself when none is there or it does not match the generated
// bindings (rebuild it after `flutter_rust_bridge_codegen generate`).
import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:skylar_desktop/features/e2ee/data/device_keys.dart';
import 'package:skylar_desktop/src/rust/frb_generated.dart';

String? _nativeLibrary() {
  final name = Platform.isMacOS
      ? 'libskylar_bridge.dylib'
      : Platform.isWindows
      ? 'skylar_bridge.dll'
      : 'libskylar_bridge.so';
  // The most recently built of the release and debug libraries.
  final built = [
    for (final profile in ['release', 'debug'])
      File('rust/skylar_bridge/target/$profile/$name'),
  ].where((f) => f.existsSync()).toList();
  if (built.isEmpty) return null;
  built.sort((a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()));
  return built.first.absolute.path;
}

Future<String?> _loadRustOrSkipReason() async {
  final path = _nativeLibrary();
  if (path == null) {
    return 'no native library; run cargo build in rust/skylar_bridge';
  }
  try {
    await RustLib.init(externalLibrary: ExternalLibrary.open(path));
    return null;
  } catch (e) {
    return 'cannot load $path (rebuild it with cargo build): $e';
  }
}

Future<void> main() async {
  final skip = await _loadRustOrSkipReason();
  const keys = RustDeviceKeys();
  final now = DateTime.utc(2027, 1, 10, 12);

  group('RustDeviceKeys', skip: skip, () {
    test('creates a device with a bundle that expires in 30 days', () async {
      final created = await keys.create(
        user: 'alice@localhost',
        deviceId: 'dev-1',
        now: now,
      );
      expect(created.deviceKeys, isNotEmpty);
      expect(created.bundle, isNotEmpty);
      expect(created.bundleExpires, now.add(const Duration(days: 30)));

      final bundle = await keys.bundle(created.deviceKeys);
      expect(bundle.bundle, created.bundle);
      expect(bundle.expires, created.bundleExpires);
    });

    test('makes signed one-time key batches of both kinds', () async {
      var blob = (await keys.create(
        user: 'alice@localhost',
        deviceId: 'dev-1',
        now: now,
      )).deviceKeys;

      for (final (kind, keyLength) in [
        (OneTimeKeyKind.x25519, 32),
        (OneTimeKeyKind.mlKem768, 1184),
      ]) {
        final made = await keys.newOneTimeKeys(blob, kind: kind, count: 4);
        expect(made.deviceKeys, isNot(blob), reason: 'blob holds new keys');
        blob = made.deviceKeys;
        final batch = made.batch;
        expect(batch.kind, kind);
        expect(batch.count, 4);
        expect(batch.root, hasLength(32));
        expect(batch.signature, isNotEmpty);
        expect(batch.keys.map((k) => k.index), [0, 1, 2, 3]);
        for (final k in batch.keys) {
          expect(k.key, hasLength(keyLength));
          expect(k.path.length % 32, 0);
        }
        expect(batch.keys.map((k) => k.keyId).toSet(), hasLength(4));
      }
      expect(OneTimeKeyKind.mlKem768.wireName, 'ml-kem-768');
    });

    test('maintain rotates the bundle only when due', () async {
      final created = await keys.create(
        user: 'alice@localhost',
        deviceId: 'dev-1',
        now: now,
      );
      final soon = await keys.maintain(
        created.deviceKeys,
        now: now.add(const Duration(hours: 1)),
      );
      expect(soon.bundleChanged, isFalse);

      final later = now.add(const Duration(days: 7));
      final rotated = await keys.maintain(soon.deviceKeys, now: later);
      expect(rotated.bundleChanged, isTrue);
      final bundle = await keys.bundle(rotated.deviceKeys);
      expect(bundle.bundle, isNot(created.bundle));
      expect(bundle.expires, later.add(const Duration(days: 30)));
    });

    test('rejects a damaged blob', () async {
      await expectLater(
        keys.bundle(Uint8List.fromList([1, 2, 3])),
        throwsA(anything),
      );
    });
  });

  test('wipe zeroes a buffer', () {
    final secret = Uint8List.fromList([1, 2, 3]);
    wipe(secret);
    expect(secret, [0, 0, 0]);
  });
}
