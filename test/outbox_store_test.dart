import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:skylar_desktop/features/xmpp/outbox_file_store.dart';
import 'package:skylar_desktop/features/xmpp/outbox_store.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_client.dart';

OutboxEntry entry(String id, {int attempts = 0}) => OutboxEntry(
  id: id,
  to: 'bob@localhost',
  stanza: '<message id="$id"><body>hi</body></message>',
  createdMs: BigInt.from(1700000000000),
  attempts: attempts,
);

void main() {
  test('the codec round-trips entries', () {
    final decoded = OutboxCodec.decode(
      OutboxCodec.encode([entry('a'), entry('b', attempts: 3)]),
    );
    expect(decoded.map((e) => e.id), ['a', 'b']);
    expect(decoded[1].attempts, 3);
    expect(decoded[0].createdMs, BigInt.from(1700000000000));
    expect(decoded[0].stanza, contains('<body>hi</body>'));
  });

  test('the codec skips malformed entries and bad files', () {
    expect(OutboxCodec.decode('not json'), isEmpty);
    expect(OutboxCodec.decode('{"id":"a"}'), isEmpty);
    final mixed = OutboxCodec.decode(
      '[{"id":"a"},${OutboxCodec.encode([entry('b')]).substring(1)}',
    );
    expect(mixed.map((e) => e.id), ['b']);
  });

  group('file store', () {
    late Directory dir;
    late FileOutboxStore store;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('outbox_test');
      store = FileOutboxStore(() async => dir);
    });
    tearDown(() => dir.deleteSync(recursive: true));

    test('saves per account and deletes the file when empty', () async {
      expect(await store.load('alice@localhost'), isEmpty);
      await store.save('alice@localhost', [entry('a')]);
      await store.save('bob@localhost/phone', [entry('b')]);
      expect((await store.load('alice@localhost')).single.id, 'a');
      expect((await store.load('bob@localhost/phone')).single.id, 'b');

      await store.save('alice@localhost', const []);
      expect(await store.load('alice@localhost'), isEmpty);
      final names = dir.listSync().map((f) => f.uri.pathSegments.last);
      expect(names, ['xmpp_outbox_bob@localhost_phone.json']);
    });

    test('the last save wins', () async {
      final first = store.save('alice@localhost', [entry('old')]);
      final second = store.save('alice@localhost', [entry('new')]);
      await Future.wait([first, second]);
      expect((await store.load('alice@localhost')).single.id, 'new');
    });
  });
}
