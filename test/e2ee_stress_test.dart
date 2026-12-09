// Stress tests of the encrypted chat path through the real Rust core, with
// in-memory servers (no network): a burst of encrypted direct messages
// through two chat repositories, and an encrypted group message fanned out
// to many members' devices. They print their timings and run only when
// asked:
//
//   SKYLAR_STRESS_TESTS=1 flutter test test/e2ee_stress_test.dart
//
// SKYLAR_STRESS_N sets the direct burst (default 1000). Needs a library
// cargo built in rust/skylar_bridge (a release build gives realistic
// numbers; the tests take the newest one).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:skylar_desktop/features/chats/domain/models.dart';
import 'package:skylar_desktop/features/e2ee/application/e2ee_messenger.dart';
import 'package:skylar_desktop/features/e2ee/application/e2ee_service.dart';
import 'package:skylar_desktop/features/e2ee/data/e2ee_store.dart';
import 'package:skylar_desktop/features/e2ee/domain/e2ee_content.dart';

import 'support/group_server.dart';
import 'support/rust_e2ee.dart';

String _ms(Duration d) => (d.inMicroseconds / 1000).toStringAsFixed(1);

Future<void> main() async {
  final rust = await loadRustOrSkipReason();
  final skip =
      rust ??
      (Platform.environment['SKYLAR_STRESS_TESTS'] == null
          ? 'stress test: set SKYLAR_STRESS_TESTS=1'
          : null);
  final n = int.tryParse(Platform.environment['SKYLAR_STRESS_N'] ?? '') ?? 1000;

  test(
    'encrypted direct burst: every message once, in order, all delivered',
    () async {
      final server = GroupServer();
      final dir = FakeKeyDirectory();
      final a = await Device.create(server, dir, 'alice@localhost', 'desk');
      final b = await Device.create(server, dir, 'bob@localhost', 'desk');
      addTearDown(() {
        a.dispose();
        b.dispose();
      });
      const peer = 'bob@localhost';

      final started = Stopwatch()..start();
      for (var i = 0; i < n; i++) {
        await a.repo.sendText(peer, 'burst ${i.toString().padLeft(5, '0')}');
      }
      final sent = started.elapsed;
      await until(
        () async => (await b.messages('alice@localhost')).length >= n,
        reason: 'all $n at bob',
        timeout: const Duration(minutes: 5),
      );
      final received = started.elapsed;
      // Bob's (encrypted) receipts come back for every message.
      await until(
        () async =>
            (await a.messages(peer))
                .every((m) => m.status == MessageStatus.delivered),
        reason: 'all receipts at alice',
        timeout: const Duration(minutes: 5),
      );
      final delivered = started.elapsed;
      await settle();

      final got = await b.messages('alice@localhost');
      expect(got, hasLength(n), reason: 'no duplicates');
      expect({for (final m in got) m.id}, hasLength(n));
      expect(
        [for (final m in got) m.text],
        [for (var i = 0; i < n; i++) 'burst ${i.toString().padLeft(5, '0')}'],
      );
      expect(got.where((m) => m.undecryptable), isEmpty);
      // ignore: avoid_print
      print(
        'direct burst: $n messages; encrypted and sent in ${_ms(sent)} ms '
        '(${_ms(sent ~/ n)} ms each), all decrypted at bob after '
        '${_ms(received)} ms, all $n receipts back after ${_ms(delivered)} '
        'ms (${(n / delivered.inMicroseconds * 1e6).toStringAsFixed(0)} '
        'messages/s with receipts)',
      );
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 10)),
  );

  test(
    'encrypted group fan-out: 20 members x 2 devices',
    () async {
      const members = 20;
      const devicesEach = 2;
      const messages = 20;
      const room = 'g-stress@$muc';
      final dir = FakeKeyDirectory();
      final setup = Stopwatch()..start();
      final services = <E2eeService>[
        for (var u = 0; u < members; u++)
          for (var d = 0; d < devicesEach; d++)
            E2eeService(
              ownUser: 'u$u@localhost',
              ownDevice: 'd$d',
              keys: dir,
              store: MemoryE2eeStore(),
            ),
      ];
      for (final s in services) {
        await dir.publish(s);
      }
      final keysCreated = setup.elapsed;
      final sender = services.first;
      final others = [for (var u = 1; u < members; u++) 'u$u@localhost'];
      final readers = services.skip(1).toList();

      var serial = 0;

      /// Sends [count] group messages from the sender; returns the timings.
      Future<String> round(String label, int count) async {
        final encrypt = <Duration>[];
        final decrypt = <Duration>[];
        final stanzas = <int>[];
        final bytes = <int>[];
        for (var m = 0; m < count; m++) {
          final id = 'msg-${serial++}';
          final content = TextContent(
            id: id,
            sentAt: DateTime.now().toUtc(),
            body: 'hello group $id',
          );
          final sw = Stopwatch()..start();
          final parts = await sender.encryptForGroupSplit(
            room,
            others,
            content,
            maxXmlBytes: E2eeMessenger.maxPayloadBytes,
          );
          encrypt.add(sw.elapsed);
          stanzas.add(parts.length);
          bytes.add(parts.fold(0, (sum, p) => sum + p.xml.length));
          for (final p in parts) {
            expect(
              p.xml.length,
              lessThanOrEqualTo(E2eeMessenger.maxPayloadBytes),
            );
          }
          // Every other device exactly once, the sender's own other one too.
          final to = [for (final p in parts) ...p.recipients];
          expect(to, hasLength(members * devicesEach - 1));
          expect(to.toSet(), hasLength(to.length));
          sw.reset();
          for (final r in readers) {
            var opened = 0;
            // A reader gets every stanza and opens the one for it.
            for (final p in parts) {
              try {
                final got = await r.decrypt(
                  p.envelope,
                  from: 'u0@localhost',
                  room: room,
                );
                expect((got.content as TextContent).body, 'hello group $id');
                opened++;
              } on E2eeException catch (e) {
                expect(e.failure, E2eeFailure.notForThisDevice);
              }
            }
            expect(opened, 1);
          }
          decrypt.add(sw.elapsed);
        }
        Duration avg(List<Duration> l) =>
            l.fold(Duration.zero, (a, b) => a + b) ~/ l.length;
        final size = bytes.reduce((a, b) => a + b) ~/ count;
        return '  $label ($count messages): encrypt ${_ms(avg(encrypt))} ms '
            '(first ${_ms(encrypt.first)} ms), ${stanzas.first}'
            '${stanzas.toSet().length > 1 ? '-${stanzas.reduce((a, b) => a > b ? a : b)}' : ''} '
            'stanza(s), $size bytes (${size ~/ readers.length} per device); '
            'decrypt ${_ms(avg(decrypt) ~/ readers.length)} ms per device';
      }

      final silent = await round(
        'silent members (no session confirmed)',
        messages,
      );

      /// Every reader answers with a direct message to the sender, which
      /// confirms its session (and, the second time, the post-quantum
      /// step the first answer started).
      Future<void> replies(int n) async {
        for (final r in readers) {
          final reply = await r.encryptForUser(
            'u0@localhost',
            TextContent(
              id: 'reply-$n-${r.ownUser}-${r.ownDevice}',
              sentAt: DateTime.now().toUtc(),
              body: 'hi',
            ),
          );
          await sender.decrypt(reply.envelope, from: r.ownUser);
        }
      }

      await replies(1);
      final replied = await round('after every device replied once', messages);
      await replies(2);
      final steady = await round('after a second reply (steady)', messages);
      // ignore: avoid_print
      print(
        'group fan-out: $members members x $devicesEach devices '
        '(${readers.length} recipient devices), keys for ${services.length} '
        'devices in ${_ms(keysCreated)} ms\n$silent\n$replied\n$steady',
      );
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 10)),
  );
}
