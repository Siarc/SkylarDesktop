// Encrypted group chats through the real Rust core: every device has its
// own E2eeService, E2eeMessenger and chat repository, and an in-memory
// "server" with one XEP-0045 room service routes groupchat payloads to the
// room's occupants (the sender's device too, as the room reflects it),
// direct payloads by bare JID, invitations and bookmarks. Needs a library
// cargo built in rust/skylar_bridge; skips itself otherwise (see
// support/rust_e2ee.dart).
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:skylar_desktop/features/chats/data/xmpp_chat_repository.dart';
import 'package:skylar_desktop/features/chats/domain/models.dart';
import 'package:skylar_desktop/features/e2ee/application/e2ee_messenger.dart';
import 'package:skylar_desktop/features/e2ee/application/e2ee_service.dart';
import 'package:skylar_desktop/features/e2ee/data/e2ee_store.dart';
import 'package:skylar_desktop/features/e2ee/data/envelope_xml.dart';
import 'package:skylar_desktop/features/e2ee/domain/e2ee_content.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_client.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_controller.dart';

import 'support/rust_e2ee.dart';

const muc = 'groups.localhost';
const alice = 'alice@localhost';
const bob = 'bob@localhost';
const carol = 'carol@localhost';

/// One payload stanza a device handed to the server.
class Sent {
  Sent(this.from, this.to, this.id, this.xml, this.storeHint);

  final GroupTransport from;
  final String to;
  final String id;
  final String xml;
  final StoreHint storeHint;
}

class Room {
  final affiliations = <String, String>{};

  /// Occupant devices by nick.
  final occupants = <String, GroupTransport>{};
  String subject = '';
}

class GroupServer {
  final devices = <GroupTransport>[];
  final rooms = <String, Room>{};
  final stanzas = <Sent>[];
  final bookmarks = <String, Map<String, Bookmark>>{};

  void toAccount(String user, XmppEvent e, {GroupTransport? except}) {
    for (final d in List.of(devices)) {
      if (d.user == user && !identical(d, except)) d.add(e);
    }
  }

  void deliver(Sent s) {
    final room = rooms[s.to];
    if (room == null) {
      final event = XmppEvent(
        kind: XmppEventKind.payload,
        jid: '${s.from.user}/${s.from.device}',
        to: s.to,
        id: s.id,
        originId: s.id,
        text: s.xml,
        namespace: EnvelopeXml.namespace,
        resumed: false,
        available: false,
      );
      return toAccount(s.to, event);
    }
    final nick = room.occupants.entries
        .firstWhere((e) => identical(e.value, s.from))
        .key;
    for (final d in room.occupants.values.toSet()) {
      d.add(groupPayload(s.to, nick, s.from.user, s.id, s.xml, d));
    }
  }

  /// A groupchat payload as the core reports it to [to].
  static XmppEvent groupPayload(
    String room,
    String nick,
    String realJid,
    String id,
    String xml,
    GroupTransport to,
  ) => XmppEvent(
    kind: XmppEventKind.payload,
    jid: '$room/$nick',
    id: id,
    originId: id,
    text: xml,
    namespace: EnvelopeXml.namespace,
    resumed: false,
    available: false,
    groupchat: true,
    room: room,
    nick: nick,
    realJid: realJid,
    outgoing: realJid == to.user,
  );
}

/// One device's connection, with the room service.
class GroupTransport
    implements XmppChatTransport, XmppPayloadTransport, XmppGroupTransport {
  GroupTransport(this.server, this.user, this.device) {
    server.devices.add(this);
  }

  final GroupServer server;
  final String user;
  final String device;
  final _events = StreamController<XmppEvent>.broadcast();
  final plain = <String>[];
  static int _n = 0;

  void add(XmppEvent e) => _events.add(e);

  @override
  Stream<XmppEvent> get events => _events.stream;

  @override
  String sendPayload({
    required String to,
    required String xml,
    StoreHint storeHint = StoreHint.none,
    bool outbox = true,
    String? fallbackBody,
    String? encryptionName,
  }) {
    final sent = Sent(this, to, '$device-s${++_n}', xml, storeHint);
    server.stanzas.add(sent);
    Timer.run(() => server.deliver(sent));
    return sent.id;
  }

  @override
  void registerPayloadNamespace(String ns) {}

  String _plain(String what) {
    plain.add(what);
    return 'plain-${++_n}';
  }

  @override
  String sendChatMessage({required String to, required String body}) =>
      _plain('message $to');

  @override
  void sendChatState({required String to, required String state}) =>
      _plain('state $to');

  @override
  void sendDisplayed({required String to, required String id}) =>
      _plain('displayed $to');

  @override
  String sendCorrection({
    required String to,
    required String replaces,
    required String body,
  }) => _plain('correction $to');

  @override
  String sendRetraction({required String to, required String target}) =>
      _plain('retraction $to');

  @override
  String sendReply({
    required String to,
    required String body,
    required String replyTo,
    String? replyToJid,
  }) => _plain('reply $to');

  @override
  String sendReaction({
    required String to,
    required String target,
    required List<String> emojis,
  }) => _plain('reaction $to');

  // --- rooms ----------------------------------------------------------------

  @override
  Future<String?> mucService() async => muc;

  JoinedRoom _joined(String room, String nick, {bool created = false}) =>
      JoinedRoom(
        room: room,
        nick: nick,
        affiliation: server.rooms[room]!.affiliations[user] ?? 'none',
        role: 'participant',
        created: created,
        subject: server.rooms[room]!.subject,
        joined: true,
      );

  @override
  Future<JoinedRoom> joinRoom(String room, String nick) async {
    final r = server.rooms[room];
    if (r == null) throw Exception('item-not-found (cancel)');
    if (r.affiliations[user] == null) {
      throw Exception('registration-required (auth)');
    }
    // Several devices of one account share a nick.
    final taken = r.occupants[nick];
    if (taken != null && taken.user != user) {
      throw Exception('conflict (cancel)');
    }
    // A second device of the same account takes a nick of its own here, so
    // the fake can route by nick.
    final key = taken == null ? nick : '$nick/$device';
    r.occupants[key] = this;
    for (final d in r.occupants.values.toSet()) {
      if (identical(d, this)) continue;
      d.add(
        XmppEvent(
          kind: XmppEventKind.occupant,
          jid: '$room/$key',
          room: room,
          nick: key,
          realJid: user,
          affiliation: r.affiliations[user],
          role: 'participant',
          resumed: false,
          available: true,
        ),
      );
    }
    return _joined(room, nick);
  }

  @override
  Future<void> leaveRoom(String room) async {
    server.rooms[room]?.occupants.removeWhere((_, d) => identical(d, this));
  }

  @override
  List<JoinedRoom> joinedRooms() => [
    for (final e in server.rooms.entries)
      for (final o in e.value.occupants.entries)
        if (identical(o.value, this)) _joined(e.key, o.key),
  ];

  @override
  List<Occupant> roomOccupants(String room) => const [];

  @override
  Future<JoinedRoom> createRoom(
    String room,
    String nick,
    RoomConfig config,
  ) async {
    if (server.rooms.containsKey(room)) throw Exception('conflict (cancel)');
    server.rooms[room] = Room()..affiliations[user] = 'owner';
    server.rooms[room]!.occupants[nick] = this;
    return _joined(room, nick, created: true);
  }

  @override
  Future<void> setRoomConfig(String room, RoomConfig config) async {}

  @override
  Future<void> destroyRoom(String room, {String? reason}) async =>
      server.rooms.remove(room);

  @override
  Future<List<RoomMember>> roomMembers(String room) async => [
    for (final e in server.rooms[room]!.affiliations.entries)
      RoomMember(jid: e.key, affiliation: e.value),
  ];

  @override
  Future<void> setRoomAffiliation(
    String room,
    String jid,
    String affiliation, {
    String? reason,
  }) async {
    final r = server.rooms[room]!;
    if (affiliation == 'none') {
      r.affiliations.remove(jid);
      final gone = r.occupants.entries
          .where((e) => e.value.user == jid)
          .toList();
      for (final e in gone) {
        r.occupants.remove(e.key);
        e.value.add(
          XmppEvent(
            kind: XmppEventKind.roomLeft,
            room: room,
            text: 'affiliation',
            resumed: false,
            available: false,
          ),
        );
      }
      for (final d in r.occupants.values.toSet()) {
        d.add(
          XmppEvent(
            kind: XmppEventKind.roomAffiliation,
            room: room,
            realJid: jid,
            affiliation: 'none',
            resumed: false,
            available: false,
          ),
        );
      }
    } else {
      r.affiliations[jid] = affiliation;
    }
  }

  @override
  Future<String> setRoomSubject(String room, String subject) async {
    server.rooms[room]!.subject = subject;
    return 'subject-${++_n}';
  }

  @override
  Future<String> sendDirectInvite(
    String to,
    String room, {
    String? reason,
  }) async {
    server.toAccount(
      to,
      XmppEvent(
        kind: XmppEventKind.roomInvite,
        jid: user,
        room: room,
        reason: reason,
        namespace: 'jabber:x:conference',
        resumed: false,
        available: false,
      ),
    );
    return 'invite-${++_n}';
  }

  @override
  Future<void> declineRoomInvite(
    String room,
    String inviter, {
    String? reason,
  }) async {}

  @override
  Future<List<Bookmark>> bookmarks() async =>
      (server.bookmarks[user] ?? const {}).values.toList();

  @override
  Future<void> setBookmark(Bookmark bookmark) async {
    (server.bookmarks[user] ??= {})[bookmark.jid] = bookmark;
    server.toAccount(
      user,
      XmppEvent(
        kind: XmppEventKind.bookmark,
        room: bookmark.jid,
        text: bookmark.name,
        nick: bookmark.nick,
        autojoin: bookmark.autojoin,
        resumed: false,
        available: false,
      ),
    );
  }

  @override
  Future<void> removeBookmark(String room) async {
    server.bookmarks[user]?.remove(room);
    server.toAccount(
      user,
      XmppEvent(
        kind: XmppEventKind.bookmarkRemoved,
        room: room,
        resumed: false,
        available: false,
      ),
    );
  }

  @override
  List<RosterItem> roster() => const [];
}

class Device {
  Device._(this.transport, this.service, this.messenger, this.repo, this.log);

  static Future<Device> create(
    GroupServer server,
    FakeKeyDirectory dir,
    String user,
    String device,
  ) async {
    final service = E2eeService(
      ownUser: user,
      ownDevice: device,
      keys: dir,
      store: MemoryE2eeStore(),
      deviceListTtl: Duration.zero,
    );
    await dir.publish(service);
    final transport = GroupTransport(server, user, device);
    final log = <String>[];
    final messenger = E2eeMessenger(
      transport: transport,
      service: service,
      log: log.add,
    );
    final repo = XmppChatRepository(
      transport: transport,
      selfJid: user,
      e2ee: messenger,
      groups: transport,
      // Everyone here is everyone's contact: invitations are accepted.
      isContact: (_) => true,
      log: log.add,
    );
    return Device._(transport, service, messenger, repo, log);
  }

  final GroupTransport transport;
  final E2eeService service;
  final E2eeMessenger messenger;
  final XmppChatRepository repo;
  final List<String> log;

  Future<List<Message>> messages(String chatId) =>
      repo.watchMessages(chatId).first;

  Future<Chat?> chat(String chatId) async {
    for (final c in await repo.watchChats().first) {
      if (c.id == chatId) return c;
    }
    return null;
  }

  Future<GroupDetails?> group(String chatId) => repo.watchGroup(chatId).first;

  void dispose() {
    repo.dispose();
    messenger.dispose();
  }
}

Future<void> until(
  FutureOr<bool> Function() check, {
  String reason = 'condition',
}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (!await check()) {
    if (DateTime.now().isAfter(deadline)) fail('timed out waiting: $reason');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

/// Lets queued timers and decrypts run.
Future<void> settle() =>
    Future<void>.delayed(const Duration(milliseconds: 300));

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
      expect((await b.messages(room)).first.reactionCounts.single.count, 1);

      await a.repo.editMessage(room, id, 'first (edited)');
      await until(() async => (await b.messages(room)).first.edited);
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
        expect(server.rooms[room]!.affiliations.containsKey(bob), isFalse);
      },
    );
  });
}
