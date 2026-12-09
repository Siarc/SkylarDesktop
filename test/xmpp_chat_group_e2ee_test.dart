// Encrypted group chats through the real Rust core: every device has its
// own E2eeService, E2eeMessenger and chat repository, and an in-memory
// "server" with one XEP-0045 room service routes groupchat payloads to the
// room's occupants (the sender's device too, as the room reflects it),
// direct payloads by bare JID, invitations and bookmarks. Needs a library
// cargo built in rust/skylar_bridge; skips itself otherwise (see
// support/rust_e2ee.dart).
import 'package:flutter_test/flutter_test.dart';
import 'package:skylar_desktop/features/chats/domain/models.dart';
import 'package:skylar_desktop/features/e2ee/application/e2ee_messenger.dart';
import 'package:skylar_desktop/features/e2ee/data/envelope_xml.dart';
import 'package:skylar_desktop/features/e2ee/domain/e2ee_content.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_client.dart';

import 'support/group_server.dart';
import 'support/rust_e2ee.dart';

const alice = 'alice@localhost';
const bob = 'bob@localhost';
const carol = 'carol@localhost';

Future<void> main() async {
  final skip = await loadRustOrSkipReason();

  group('encrypted group chats', skip: skip, () {
    late GroupServer server;
    late FakeKeyDirectory dir;
    late Device a;
    late Device a2;
    late Device b;
    late Device c;
    final extra = <Device>[];

    setUp(() async {
      server = GroupServer();
      dir = FakeKeyDirectory();
      a = await Device.create(server, dir, alice, 'desk');
      a2 = await Device.create(server, dir, alice, 'laptop');
      b = await Device.create(server, dir, bob, 'desk');
      c = await Device.create(server, dir, carol, 'desk');
    });
    tearDown(() {
      for (final d in [a, a2, b, c, ...extra]) {
        d.dispose();
      }
      extra.clear();
    });

    Future<String> createGroup() async {
      final room = await a.repo.createGroup('Team', [bob, carol]);
      // Invitations from contacts are accepted; Alice's laptop follows the
      // bookmark.
      await until(
        () async =>
            (await b.group(room))?.joined == true &&
            (await c.group(room))?.joined == true &&
            (await a2.group(room))?.joined == true,
        reason: 'everyone in the room',
      );
      return room;
    }

    test('one stanza fans out to every member device, no receipts', () async {
      final room = await createGroup();
      expect(room, endsWith('@$muc'));
      expect((await b.chat(room))!.kind, ChatKind.group);
      expect((await b.chat(room))!.title, 'Team');
      expect((await b.chat(room))!.encrypted, isTrue);
      expect((await a.group(room))!.myRole, GroupRole.owner);
      expect([
        for (final m in (await a.group(room))!.members) m.jid,
      ], unorderedEquals([alice, bob, carol]));

      server.stanzas.clear();
      await a.repo.sendText(room, 'hello team');
      expect(server.stanzas, hasLength(1));
      final stanza = server.stanzas.single;
      expect(stanza.to, room);
      expect(stanza.xml, isNot(contains('hello')));
      expect(stanza.storeHint, StoreHint.store);

      for (final d in [b, c]) {
        await until(
          () async => (await d.messages(room)).isNotEmpty,
          reason: '${d.transport.user} got it',
        );
        final got = (await d.messages(room)).single;
        expect(got.text, 'hello team');
        expect(got.senderJid, alice);
        expect(got.outgoing, isFalse);
      }
      // Alice's other device shows it as hers.
      await until(() async => (await a2.messages(room)).isNotEmpty);
      expect((await a2.messages(room)).single.outgoing, isTrue);
      // Alice's own device holds it once, from sending.
      expect(await a.messages(room), hasLength(1));

      // No receipts and no read markers in groups.
      await b.repo.markRead(room);
      await settle();
      expect(server.stanzas, hasLength(1));
      expect([
        for (final d in [a, a2, b, c]) ...d.transport.plain,
      ], isEmpty);
      expect(
        (await a.messages(room)).single.status,
        isNot(MessageStatus.delivered),
      );
    });

    test('typing, replies, reactions, edits and deletions work', () async {
      final room = await createGroup();
      await a.repo.sendText(room, 'first');
      await until(() async => (await c.messages(room)).isNotEmpty);
      final id = (await a.messages(room)).single.id;

      b.repo.setTyping(room, true);
      await until(() async => (await a.chat(room))!.typing);

      await b.repo.sendText(room, 'a reply', replyTo: id);
      await until(() async => (await c.messages(room)).length == 2);
      expect((await c.messages(room)).last.replyTo, id);
      expect((await c.messages(room)).last.senderJid, bob);
      expect((await a.chat(room))!.typing, isFalse);

      await c.repo.toggleReaction(room, id, '👍');
      await until(
        () async => (await a.messages(room)).first.reactions[carol] != null,
      );
      await until(
        () async => (await b.messages(room)).first.reactionCounts.isNotEmpty,
      );
      expect((await b.messages(room)).first.reactionCounts.single.count, 1);

      await a.repo.editMessage(room, id, 'first (edited)');
      await until(() async => (await b.messages(room)).first.edited);
      await until(() async => (await c.messages(room)).first.edited);
      expect((await c.messages(room)).first.text, 'first (edited)');

      // Bob can't edit or delete Alice's message: his client won't, and a
      // forged one is ignored by everyone.
      await b.repo.editMessage(room, id, 'hijacked');
      await b.messenger.sendToRoom(
        room,
        [alice, carol],
        CorrectionContent(
          id: 'forged',
          sentAt: DateTime.now().toUtc(),
          replaces: id,
          body: 'hijacked',
        ),
      );
      await b.messenger.sendToRoom(
        room,
        [alice, carol],
        RetractionContent(
          id: 'forged2',
          sentAt: DateTime.now().toUtc(),
          retracts: id,
        ),
      );
      await settle();
      expect((await c.messages(room)).first.text, 'first (edited)');
      expect((await c.messages(room)).first.deleted, isFalse);

      await a.repo.deleteForEveryone(room, id);
      await until(() async => (await c.messages(room)).first.deleted);
    });

    test('envelopes bound to another chat are dropped', () async {
      final room = await createGroup();
      // Bob sends Carol a direct message; replayed into the room it claims
      // the wrong conversation.
      await b.repo.sendText(carol, 'just for you');
      await until(() async => (await c.messages(bob)).isNotEmpty);
      final direct = server.stanzas.lastWhere((s) => s.to == carol);
      c.transport.add(
        GroupServer.groupPayload(
          room,
          'bob',
          bob,
          'replay-1',
          direct.xml,
          c.transport,
        ),
      );
      // And a room message replayed as a direct message from Bob.
      await b.repo.sendText(room, 'for the team');
      await until(() async => (await c.messages(room)).isNotEmpty);
      final grouped = server.stanzas.lastWhere((s) => s.to == room);
      c.transport.add(
        XmppEvent(
          kind: XmppEventKind.payload,
          jid: '$bob/desk',
          id: 'replay-2',
          text: grouped.xml,
          namespace: EnvelopeXml.namespace,
          resumed: false,
          available: false,
        ),
      );
      // Or into another room.
      c.transport.add(
        GroupServer.groupPayload(
          'other@$muc',
          'bob',
          bob,
          'replay-3',
          grouped.xml,
          c.transport,
        ),
      );
      await settle();
      expect(
        [for (final m in await c.messages(room)) m.text],
        ['for the team'],
      );
      expect([for (final m in await c.messages(bob)) m.text], ['just for you']);
      expect(await c.chat('other@$muc'), isNull);
      expect(c.log.where((l) => l.contains('wrongConversation')), hasLength(3));
    });

    test('a message that left this device out is skipped silently', () async {
      final room = await createGroup();
      // Carol's new device joins after the message was sent.
      await a.repo.sendText(room, 'before you came');
      await until(() async => (await c.messages(room)).isNotEmpty);
      final old = server.stanzas.lastWhere((s) => s.to == room);
      final c2 = await Device.create(server, dir, carol, 'laptop');
      extra.add(c2);
      await c2.repo.acceptGroupInvite(room); // no pending invite: no-op
      await c2.transport.joinRoom(room, 'carol');
      await c2.transport.setBookmark(
        Bookmark(jid: room, name: 'Team', autojoin: true),
      );
      await until(() async => (await c2.group(room))?.joined == true);
      c2.transport.add(
        GroupServer.groupPayload(
          room,
          'alice',
          alice,
          old.id,
          old.xml,
          c2.transport,
        ),
      );
      await settle();
      expect(await c2.messages(room), isEmpty);
      // The next message includes the new device.
      await a.repo.sendText(room, 'welcome');
      await until(() async => (await c2.messages(room)).isNotEmpty);
      expect((await c2.messages(room)).single.text, 'welcome');
    });

    test(
      'a removed member gets nothing more; leaving reaches every device',
      () async {
        final room = await createGroup();
        await a.repo.removeGroupMember(room, carol);
        await until(() async => (await c.group(room))!.removed);
        // Her own bookmark removal comes back to her device: the group
        // stays, read-only.
        await settle();
        expect((await c.group(room))?.removed, isTrue);
        expect([
          for (final m in (await a.group(room))!.members) m.jid,
        ], unorderedEquals([alice, bob]));
        // Carol can't send any more.
        await c.repo.sendText(room, 'still here?');
        expect((await c.messages(room)).single.status, MessageStatus.failed);

        server.stanzas.clear();
        await a.repo.sendText(room, 'after carol');
        await until(() async => (await b.messages(room)).isNotEmpty);
        // Delivered to Carol anyway (a server bug, say): not for her devices.
        final s = server.stanzas.single;
        c.transport.add(
          GroupServer.groupPayload(
            room,
            'alice',
            alice,
            s.id,
            s.xml,
            c.transport,
          ),
        );
        await settle();
        expect(
          [for (final m in await c.messages(room)) m.text],
          ['still here?'],
        );

        // Bob leaves on one device: the bookmark goes, so all his devices go.
        final b2 = await Device.create(server, dir, bob, 'laptop');
        extra.add(b2);
        await b2.transport.setBookmark(
          Bookmark(jid: room, name: 'Team', autojoin: true),
        );
        await until(() async => (await b2.group(room))?.joined == true);
        await b.repo.leaveGroup(room);
        expect(await b.chat(room), isNull);
        await until(() async => await b2.chat(room) == null);
        // Bob can't give up his membership himself: Alice's device (owner)
        // does it when it sees his leave announcement.
        await until(
          () async => !server.rooms[room]!.affiliations.containsKey(bob),
          reason: 'bob removed by the owner',
        );
        expect(b.transport.affiliationChanges, isEmpty);
        expect(a.transport.affiliationChanges, contains('$alice: $bob none'));
      },
    );

    test('many silent members: one message split over stanzas', () async {
      // Five more members with two devices each: 13 devices besides Alice's
      // desk, none of which ever replied, so each costs a full handshake
      // (about 7.8 KB): one envelope would pass the stanza limit.
      final users = [for (var i = 1; i <= 5; i++) 'u$i@localhost'];
      for (final u in users) {
        extra.add(await Device.create(server, dir, u, 'desk'));
        extra.add(await Device.create(server, dir, u, 'laptop'));
      }
      final room = await a.repo.createGroup('Big', [bob, carol, ...users]);
      final readers = [a2, b, c, ...extra];
      await until(() async {
        for (final d in readers) {
          if ((await d.group(room))?.joined != true) return false;
        }
        return true;
      }, reason: 'everyone in the room');
      server.stanzas.clear();
      await a.repo.sendText(room, 'hello everyone');
      expect(server.stanzas.length, greaterThan(1));
      for (final s in server.stanzas) {
        expect(s.xml.length, lessThanOrEqualTo(E2eeMessenger.maxPayloadBytes));
      }
      for (final d in readers) {
        await until(
          () async => (await d.messages(room)).isNotEmpty,
          reason: '${d.transport.user}/${d.transport.device} got it',
        );
      }
      await settle();
      for (final d in readers) {
        final list = await d.messages(room);
        expect(list, hasLength(1), reason: 'once at ${d.transport.user}');
        expect(list.single.text, 'hello everyone');
        expect(list.single.undecryptable, isFalse);
      }
      // Alice's own message: once, acked by its last stanza.
      await until(
        () async =>
            (await a.messages(room)).single.status == MessageStatus.sent,
        reason: 'the ack',
      );
      expect(a.log.where((l) => l.contains('split into')), hasLength(1));
    });

    test(
      'four members: everyone gets everyone else\'s messages once',
      () async {
        final d = await Device.create(server, dir, 'dave@localhost', 'desk');
        extra.add(d);
        final room = await a.repo.createGroup('Four', [
          bob,
          carol,
          'dave@localhost',
        ]);
        await until(
          () async =>
              (await b.group(room))?.joined == true &&
              (await c.group(room))?.joined == true &&
              (await d.group(room))?.joined == true &&
              (await a2.group(room))?.joined == true,
          reason: 'everyone in the room',
        );
        // Everyone knows everyone (members and occupants).
        for (final x in [a, b, c, d]) {
          await until(
            () async =>
                (await x.group(room))!.members.length == 4 &&
                (await x.chat(room))!.memberCount == 4,
            reason: '${x.transport.user} sees four members',
          );
        }
        final senders = {alice: a, bob: b, carol: c, 'dave@localhost': d};
        server.stanzas.clear();
        for (final e in senders.entries) {
          for (var i = 0; i < 3; i++) {
            await e.value.repo.sendText(room, '${e.key} #$i');
          }
        }
        // One stanza per message, whatever the number of member devices.
        expect(server.stanzas, hasLength(12));
        for (final x in [a, a2, b, c, d]) {
          await until(
            () async => (await x.messages(room)).length == 12,
            reason: '${x.transport.user}/${x.transport.device} has all 12',
          );
        }
        await settle();
        for (final x in [a, a2, b, c, d]) {
          final list = await x.messages(room);
          expect(list, hasLength(12), reason: 'no duplicates');
          for (final m in list) {
            // Correct sender, and ours shown as ours.
            expect(m.text, startsWith('${m.senderJid} #'));
            expect(m.outgoing, m.senderJid == x.transport.user);
          }
          // Per-sender order kept.
          for (final user in senders.keys) {
            expect(
              [
                for (final m in list)
                  if (m.senderJid == user) m.text,
              ],
              ['$user #0', '$user #1', '$user #2'],
            );
          }
        }
      },
    );

    test(
      'leaving: announcement, a line for everyone, removal, no more copies',
      () async {
        final room = await createGroup();
        await c.repo.sendText(room, 'bye all');
        await until(() async => (await b.messages(room)).isNotEmpty);

        server.stanzas.clear();
        await c.repo.leaveGroup(room);
        expect(await c.chat(room), isNull);
        // One announcement, encrypted, archived (store hint).
        final announcement = server.stanzas.single;
        expect(announcement.to, room);
        expect(announcement.storeHint, StoreHint.store);
        expect(announcement.xml, isNot(contains('leave')));

        for (final x in [a, a2, b]) {
          await until(
            () async =>
                (await x.messages(room))
                    .any((m) => m.groupEvent == GroupEvent.memberLeft),
            reason: '${x.transport.user} shows that carol left',
          );
          final line = (await x.messages(room)).last;
          expect(line.senderJid, carol);
          expect(line.text, endsWith('left the group'));
          // Not unread, and carol gone from the member list.
          expect([
            for (final m in (await x.group(room))!.members) m.jid,
          ], isNot(contains(carol)));
        }
        expect((await b.chat(room))!.unreadCount, 1); // just "bye all"
        // Removed by the owner (Alice), not by herself.
        await until(
          () async => !server.rooms[room]!.affiliations.containsKey(carol),
          reason: 'carol removed',
        );
        expect(c.transport.affiliationChanges, isEmpty);

        // Messages after that are not encrypted for Carol's devices.
        server.stanzas.clear();
        await b.repo.sendText(room, 'after carol left');
        await until(
          () async =>
              (await a.messages(room)).any((m) => m.text == 'after carol left'),
        );
        final s = server.stanzas.single;
        // Even if the room sent it to her: nothing in it for her device.
        expect(
          await c.service
              .decrypt(envelopeOf(s.xml), from: bob, room: room)
              .then((_) => 'opened', onError: (Object e) => '$e'),
          isNot('opened'),
        );
      },
    );

    test('a member who announced leaving gets no copies at once', () async {
      final room = await createGroup();
      // Carol's announcement reaches Bob before any owner removes her.
      await c.messenger.sendToRoom(room, [
        alice,
        bob,
      ], GroupLeaveContent(id: 'bye-1', sentAt: DateTime.now().toUtc()));
      // She is still in the room: Bob waits for her to go...
      await settle();
      expect(
        (await b.messages(room)).where((m) => m.groupEvent != null),
        isEmpty,
      );
      // ...and when she stays, the announcement is dropped (an old one from
      // the archive, say, after she came back).
      await Future<void>.delayed(const Duration(milliseconds: 400));
      await c.transport.leaveRoom(room);
      await settle();
      expect(
        (await b.messages(room)).where((m) => m.groupEvent != null),
        isEmpty,
      );

      // A fresh announcement while she is out of the room counts at once,
      // for fan-out too, before any owner acts.
      await c.messenger.sendToRoom(room, [
        alice,
        bob,
      ], GroupLeaveContent(id: 'bye-2', sentAt: DateTime.now().toUtc()));
      // (Out of the room, the fake doesn't route her stanza: hand it over.)
      final s = server.stanzas.last;
      b.transport.add(
        GroupServer.groupPayload(
          room,
          'carol',
          carol,
          s.id,
          s.xml,
          b.transport,
        ),
      );
      await until(
        () async => (await b.messages(room)).any((m) => m.groupEvent != null),
        reason: 'the line at bob',
      );
      server.stanzas.clear();
      await b.repo.sendText(room, 'without carol');
      final env = envelopeOf(server.stanzas.single.xml);
      final opened = await c.service
          .decrypt(env, from: bob, room: room)
          .then((_) => true, onError: (Object _) => false);
      expect(opened, isFalse);
    });
  });
}
