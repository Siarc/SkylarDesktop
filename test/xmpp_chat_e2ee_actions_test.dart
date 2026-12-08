// Edits, deletions, replies and reactions inside the encrypted envelope,
// through the real Rust core (see xmpp_chat_e2ee_test.dart for the fake
// server). Skips itself without a cargo-built library.
import 'package:flutter_test/flutter_test.dart';
import 'package:skylar_desktop/features/chats/domain/models.dart';
import 'package:skylar_desktop/features/e2ee/domain/e2ee_content.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_client.dart';

import 'support/rust_e2ee.dart';
import 'xmpp_chat_e2ee_test.dart' show Device, FakeServer, until;

const alice = 'alice@localhost';
const bob = 'bob@localhost';

Future<void> main() async {
  final skip = await loadRustOrSkipReason();

  group('encrypted message actions', skip: skip, () {
    late FakeServer server;
    late FakeKeyDirectory dir;
    late Device a;
    late Device b;

    setUp(() async {
      server = FakeServer();
      dir = FakeKeyDirectory();
      a = await Device.create(server, dir, alice, 'desk');
      b = await Device.create(server, dir, bob, 'desk');
    });
    tearDown(() {
      a.dispose();
      b.dispose();
    });

    Future<Message> first(Device d, String chat) async =>
        (await d.messages(chat)).first;

    /// A sends "hello" and B has it.
    Future<String> hello() async {
      await a.repo.sendText(bob, 'hello');
      await until(() async => (await b.messages(alice)).isNotEmpty);
      return (await first(a, bob)).id;
    }

    test('an edit reaches the other side, marked edited', () async {
      final id = await hello();
      await a.repo.editMessage(bob, id, 'hello there');
      expect((await first(a, bob)).edited, isTrue);
      await until(
        () async => (await first(b, alice)).text == 'hello there',
        reason: 'correction',
      );
      expect((await first(b, alice)).edited, isTrue);
      final stanza = server.stanzas.last;
      expect(stanza.storeHint, StoreHint.store);
      expect(stanza.xml, isNot(contains('there')));
      expect(a.transport.plain, isEmpty);
    });

    test('nobody else can edit or delete a message', () async {
      final id = await hello();
      // B tries to edit and retract A's message with forged contents.
      await b.messenger.send(
        alice,
        CorrectionContent(
          id: 'c1',
          sentAt: DateTime.now().toUtc(),
          replaces: id,
          body: 'forged',
        ),
      );
      await b.messenger.send(
        alice,
        RetractionContent(
          id: 'r1',
          sentAt: DateTime.now().toUtc(),
          retracts: id,
        ),
      );
      await until(
        () => a.log.where((l) => l.contains('Ignored')).length == 2,
        reason: 'both refused',
      );
      final m = await first(a, bob);
      expect((m.text, m.edited, m.deleted), ('hello', false, false));
    });

    test('delete for everyone shows "deleted" on both sides', () async {
      final id = await hello();
      await a.repo.deleteForEveryone(bob, id);
      expect((await first(a, bob)).deleted, isTrue);
      await until(
        () async => (await first(b, alice)).deleted,
        reason: 'retraction',
      );
      expect((await first(b, alice)).text, '');
      expect(a.transport.plain, isEmpty);
    });

    test('delete for me stays on this device', () async {
      final id = await hello();
      final before = server.stanzas.length;
      b.repo.deleteForMe(alice, id);
      expect(await b.messages(alice), isEmpty);
      expect(await a.messages(bob), hasLength(1));
      expect(server.stanzas.length, before, reason: 'nothing sent');
    });

    test('a reply carries the original id', () async {
      final id = await hello();
      await b.repo.sendText(alice, 'hi!', replyTo: id);
      await until(
        () async => (await a.messages(bob)).length == 2,
        reason: 'reply',
      );
      final reply = (await a.messages(bob)).last;
      expect((reply.text, reply.replyTo), ('hi!', id));
    });

    test('reactions: one set per sender, toggled', () async {
      final id = await hello();
      await b.repo.toggleReaction(alice, id, '👍');
      await until(
        () async => (await first(a, bob)).reactions[bob]?.single == '👍',
        reason: 'reaction',
      );
      await b.repo.toggleReaction(alice, id, '❤️');
      await until(
        () async => (await first(a, bob)).reactions[bob]?.length == 2,
        reason: 'second reaction',
      );
      await b.repo.toggleReaction(alice, id, '👍');
      await b.repo.toggleReaction(alice, id, '❤️');
      await until(
        () async => (await first(a, bob)).reactions.isEmpty,
        reason: 'removed',
      );
      await a.repo.toggleReaction(bob, id, '😂');
      final mine = await first(a, bob);
      expect(mine.reactionCounts, const [ReactionCount('😂', 1, mine: true)]);
      await until(
        () async => (await first(b, alice)).reactions[alice]?.single == '😂',
        reason: 'own reaction reaches B',
      );
      expect(b.transport.plain, isEmpty);
    });
  });
}
