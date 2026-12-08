// Drives E2eeService through the real Rust core: Alice on two devices and
// Bob talk through an in-memory key directory. Like device_keys_test.dart,
// it needs a library cargo built:
//
//   (cd rust/skylar_bridge && cargo build)
//
// and skips itself when none is there or it does not match the generated
// bindings (rebuild it after `flutter_rust_bridge_codegen generate`).
import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:skylar_desktop/core/server/key_directory.dart'
    show KeyPoolRemaining;
import 'package:skylar_desktop/features/e2ee/application/device_key_maintainer.dart';
import 'package:skylar_desktop/features/e2ee/application/e2ee_service.dart';
import 'package:skylar_desktop/features/e2ee/data/device_keys.dart';
import 'package:skylar_desktop/features/e2ee/data/e2ee_store.dart';
import 'package:skylar_desktop/features/e2ee/data/envelope_xml.dart';
import 'package:skylar_desktop/features/e2ee/data/peer_key_source.dart';
import 'package:skylar_desktop/features/e2ee/domain/e2ee_content.dart';
import 'package:skylar_desktop/src/rust/frb_generated.dart';

import 'support/account_fakes.dart' as fakes;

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

int _id = 0;

TextContent text(String body) => TextContent(
  id: 'm${_id++}',
  sentAt: DateTime.now().toUtc(),
  body: body,
);

String bodyOf(DecryptedMessage m) => (m.content as TextContent).body;

Future<void> main() async {
  final skip = await _loadRustOrSkipReason();

  group('E2eeService', skip: skip, () {
    late FakeKeyDirectory dir;
    late E2eeService alice;
    late E2eeService alice2;
    late E2eeService bob;

    E2eeService service(String user, String device, [E2eeStore? store]) =>
        E2eeService(
          ownUser: user,
          ownDevice: device,
          keys: dir,
          store: store ?? MemoryE2eeStore(),
          deviceListTtl: Duration.zero,
        );

    setUp(() async {
      dir = FakeKeyDirectory();
      alice = service('alice@localhost', 'desktop');
      alice2 = service('alice@localhost', 'laptop');
      bob = service('bob@localhost', 'desktop');
      for (final s in [alice, alice2, bob]) {
        await dir.publish(s);
      }
    });

    test('first message, reply and every device', () async {
      final first = await alice.encryptForUser('bob@localhost', text('hi bob'));
      expect(first.to, 'bob@localhost');
      expect(first.recipients, [
        const DeviceAddress('alice@localhost', 'laptop'),
        const DeviceAddress('bob@localhost', 'desktop'),
      ]);
      expect(first.xml, startsWith('<skylar-enc xmlns="urn:skylar:e2ee:0">'));

      final atBob = await bob.decrypt(
        EnvelopeXml.fromText(first.base64)!,
        from: 'alice@localhost/desktop',
      );
      expect(bodyOf(atBob), 'hi bob');
      expect(atBob.sender, const DeviceAddress('alice@localhost', 'desktop'));
      expect(atBob.chatJid, 'alice@localhost');
      expect(atBob.outgoing, isFalse);
      expect(atBob.newSession, isTrue);

      // Alice's laptop sees her own sent message, in the chat with Bob.
      final atLaptop = await alice2.decrypt(first.envelope);
      expect(bodyOf(atLaptop), 'hi bob');
      expect(atLaptop.chatJid, 'bob@localhost');
      expect(atLaptop.outgoing, isTrue);

      final reply = await bob.encryptForUser(
        'alice@localhost',
        TextContent(
          id: 'r1',
          sentAt: DateTime.now().toUtc(),
          body: 'hi alice',
          replyTo: atBob.content.id,
        ),
      );
      for (final s in [alice, alice2]) {
        final m = await s.decrypt(reply.envelope, from: 'bob@localhost');
        expect(bodyOf(m), 'hi alice');
        expect((m.content as TextContent).replyTo, atBob.content.id);
        expect(m.chatJid, 'bob@localhost');
      }

      // Back and forth; no new sessions after the first exchange.
      final claims = dir.claims;
      for (var i = 0; i < 4; i++) {
        final m = await alice2.encryptForUser('bob@localhost', text('n$i'));
        expect(bodyOf(await bob.decrypt(m.envelope)), 'n$i');
        expect(bodyOf(await alice.decrypt(m.envelope)), 'n$i');
      }
      expect(dir.claims, claims);
    });

    test('other content types travel too', () async {
      final now = DateTime.utc(2027, 1, 1, 12);
      final contents = <E2eeContent>[
        CorrectionContent(id: 'c', sentAt: now, replaces: 'm1', body: 'fixed'),
        ReactionContent(id: 'r', sentAt: now, to: 'm1', reactions: ['👍']),
        ReceiptContent(id: 'd', sentAt: now, of: ['m1', 'm2']),
        DisplayedContent(id: 'v', sentAt: now, upTo: 'm2'),
        TypingContent(id: 't', sentAt: now, state: TypingState.composing),
        CallSignalContent(id: 's', sentAt: now, signal: '{"t":"call_inv"}'),
      ];
      for (final c in contents) {
        final m = await alice.encryptForUser('bob@localhost', c);
        final got = (await bob.decrypt(m.envelope)).content;
        expect(got.runtimeType, c.runtimeType);
        expect(got.id, c.id);
        expect(got.sentAt, now);
      }
    });

    test('a removed device gets nothing; an added one is included', () async {
      final m = await bob.encryptForUser('alice@localhost', text('both'));
      await alice.decrypt(m.envelope);
      await alice2.decrypt(m.envelope);

      dir.bundles.remove(const DeviceAddress('alice@localhost', 'laptop'));
      final m2 = await bob.encryptForUser('alice@localhost', text('one'));
      expect(m2.recipients, [const DeviceAddress('alice@localhost', 'desktop')]);
      expect(bodyOf(await alice.decrypt(m2.envelope)), 'one');
      await expectLater(
        alice2.decrypt(m2.envelope),
        throwsA(
          isA<E2eeException>().having(
            (e) => e.failure,
            'failure',
            E2eeFailure.notForThisDevice,
          ),
        ),
      );

      final bob2 = service('bob@localhost', 'tablet');
      await dir.publish(bob2);
      final m3 = await alice.encryptForUser('bob@localhost', text('three'));
      expect(m3.recipients, hasLength(2));
      expect(bodyOf(await bob2.decrypt(m3.envelope)), 'three');
      expect(bodyOf(await bob.decrypt(m3.envelope)), 'three');
    });

    test('state survives a restart', () async {
      final storage = await Directory.systemTemp.createTemp('e2ee_test');
      addTearDown(() => storage.delete(recursive: true));
      final bobStore = FileE2eeStore(directory: () async => storage);
      var bobFile = service('bob@localhost', 'phone', bobStore);
      await dir.publish(bobFile);

      final m = await alice.encryptForUser('bob@localhost', text('before'));
      expect(bodyOf(await bobFile.decrypt(m.envelope)), 'before');
      expect(
        File('${storage.path}/${FileE2eeStore.fileName}').existsSync(),
        isTrue,
      );

      // Bob's app restarts: a new service on the same file.
      bobFile = service('bob@localhost', 'phone', bobStore);
      expect(await bobFile.hasDeviceKeys, isTrue);
      final r = await bobFile.encryptForUser('alice@localhost', text('after'));
      expect(bodyOf(await alice.decrypt(r.envelope)), 'after');
      final m2 = await alice.encryptForUser('bob@localhost', text('again'));
      expect(bodyOf(await bobFile.decrypt(m2.envelope)), 'again');

      // Another account's state is not picked up.
      final other = service('carol@localhost', 'phone', bobStore);
      expect(await other.hasDeviceKeys, isFalse);
    });

    test('tampering and replays are refused without harm', () async {
      final m = await alice.encryptForUser('bob@localhost', text('first'));
      await bob.decrypt(m.envelope);
      await expectLater(
        bob.decrypt(m.envelope),
        throwsA(
          isA<E2eeException>().having(
            (e) => e.failure,
            'failure',
            E2eeFailure.duplicate,
          ),
        ),
      );

      final m2 = await alice.encryptForUser('bob@localhost', text('second'));
      final bad = Uint8List.fromList(m2.envelope);
      bad[bad.length - 30] ^= 1;
      await expectLater(
        bob.decrypt(bad),
        throwsA(
          isA<E2eeException>().having(
            (e) => e.failure,
            'failure',
            E2eeFailure.undecryptable,
          ),
        ),
      );
      expect(bodyOf(await bob.decrypt(m2.envelope)), 'second');

      // A stanza from someone else carrying Alice's envelope.
      final m3 = await alice.encryptForUser('bob@localhost', text('third'));
      await expectLater(
        bob.decrypt(m3.envelope, from: 'mallory@localhost/x'),
        throwsA(
          isA<E2eeException>().having(
            (e) => e.failure,
            'failure',
            E2eeFailure.wrongSender,
          ),
        ),
      );
      expect(bodyOf(await bob.decrypt(m3.envelope)), 'third');
    });

    test('lost sessions heal with the next message', () async {
      final m = await alice.encryptForUser('bob@localhost', text('hello'));
      await bob.decrypt(m.envelope);
      final r = await bob.encryptForUser('alice@localhost', text('hi'));
      await alice.decrypt(r.envelope);

      // Bob loses his state but keeps his device keys.
      final keys = await bob.updateDeviceKeys((k) async => (k, Uint8List.fromList(k)));
      await bob.clear();
      await bob.adoptDeviceKeys(keys);
      final m2 = await alice.encryptForUser('bob@localhost', text('lost'));
      await expectLater(
        bob.decrypt(m2.envelope),
        throwsA(
          isA<E2eeException>().having(
            (e) => e.failure,
            'failure',
            E2eeFailure.noSession,
          ),
        ),
      );
      // Bob writes again with a fresh session; Alice accepts it.
      final r2 = await bob.encryptForUser('alice@localhost', text('back'));
      expect((await alice.decrypt(r2.envelope)).newSession, isTrue);
      final m3 = await alice.encryptForUser('bob@localhost', text('welcome'));
      expect(bodyOf(await bob.decrypt(m3.envelope)), 'welcome');
    });

    test('an incoming session with a changed key waits for trust', () async {
      final m = await alice.encryptForUser('bob@localhost', text('hello'));
      await bob.decrypt(m.envelope);

      // Bob reinstalls: same device id, new keys. His new app writes first.
      final newBob = service('bob@localhost', 'desktop');
      await dir.publish(newBob);
      final desktop = const DeviceAddress('bob@localhost', 'desktop');
      final hello = await newBob.encryptForUser('alice@localhost', text('new'));
      await expectLater(
        alice.decrypt(hello.envelope),
        throwsA(
          isA<E2eeException>()
              .having(
                (e) => e.failure,
                'failure',
                E2eeFailure.safetyNumberChanged,
              )
              .having((e) => e.device, 'device', desktop),
        ),
      );
      await alice.trustNewIdentity(desktop);
      expect(bodyOf(await alice.decrypt(hello.envelope)), 'new');
      final m2 = await alice.encryptForUser('bob@localhost', text('ok'));
      expect(m2.safetyNumberChanged, isEmpty);
      expect(bodyOf(await newBob.decrypt(m2.envelope)), 'ok');
    });

    test('an outgoing session with a changed key leaves it out', () async {
      final bobTablet = service('bob@localhost', 'tablet');
      await dir.publish(bobTablet);
      final m = await alice.encryptForUser('bob@localhost', text('hello'));
      await bob.decrypt(m.envelope);
      await bobTablet.decrypt(m.envelope);

      // Bob reinstalls his desktop; Alice must start a new session with it
      // (for example after it reported that it can't decrypt).
      final newBob = service('bob@localhost', 'desktop');
      await dir.publish(newBob);
      final desktop = const DeviceAddress('bob@localhost', 'desktop');
      await alice.resetSession(desktop);
      final m2 = await alice.encryptForUser('bob@localhost', text('tablet'));
      expect(m2.safetyNumberChanged, [desktop]);
      expect(m2.recipients, isNot(contains(desktop)));
      expect(bodyOf(await bobTablet.decrypt(m2.envelope)), 'tablet');

      // With only the changed device left, nothing is sent.
      dir.bundles.remove(const DeviceAddress('bob@localhost', 'tablet'));
      await expectLater(
        alice.encryptForUser('bob@localhost', text('?')),
        throwsA(
          isA<E2eeException>()
              .having(
                (e) => e.failure,
                'failure',
                E2eeFailure.safetyNumberChanged,
              )
              .having((e) => e.device, 'device', desktop),
        ),
      );

      await alice.trustNewIdentity(desktop);
      final m3 = await alice.encryptForUser('bob@localhost', text('trusted'));
      expect(m3.recipients, contains(desktop));
      expect(bodyOf(await newBob.decrypt(m3.envelope)), 'trusted');
    });

    test('a decrypt that used one-time keys refills the pools', () async {
      // Bob's own key directory reports low pools.
      final bobDirectory = fakes.FakeKeyDirectory()
        ..remaining = const KeyPoolRemaining(x25519: 1, mlKem768: 1);
      final maintainer = DeviceKeyMaintainer(
        service: bob,
        directory: bobDirectory,
      );
      addTearDown(maintainer.dispose);
      final used = <void>[];
      final sub = bob.oneTimeKeysUsed.listen(used.add);
      addTearDown(sub.cancel);

      final first = await alice.encryptForUser('bob@localhost', text('hi'));
      expect(bodyOf(await bob.decrypt(first.envelope)), 'hi');
      await Future<void>.delayed(Duration.zero);
      await maintainer.settled;
      expect(used, hasLength(1));
      expect(bobDirectory.statusChecks, greaterThanOrEqualTo(1));
      expect(bobDirectory.batches.map((b) => b.kind), [
        OneTimeKeyKind.x25519,
        OneTimeKeyKind.mlKem768,
      ]);
      expect(bobDirectory.batches.first.count, DeviceKeyMaintainer.batchSize);

      // Later messages in the session use no one-time keys.
      final next = await alice.encryptForUser('bob@localhost', text('again'));
      await bob.decrypt(next.envelope);
      await Future<void>.delayed(Duration.zero);
      await maintainer.settled;
      expect(used, hasLength(1));
      expect(bobDirectory.batches, hasLength(2));
    });

    test('no devices, no keys', () async {
      await expectLater(
        alice.encryptForUser('nobody@localhost', text('?')),
        throwsA(
          isA<E2eeException>().having(
            (e) => e.failure,
            'failure',
            E2eeFailure.noRecipients,
          ),
        ),
      );
      final fresh = service('dave@localhost', 'desktop');
      await expectLater(
        fresh.encryptForUser('bob@localhost', text('?')),
        throwsA(
          isA<E2eeException>().having(
            (e) => e.failure,
            'failure',
            E2eeFailure.notReady,
          ),
        ),
      );
    });
  });
}
