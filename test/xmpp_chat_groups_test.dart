// Group chats in the chat repository's plain-text mode (the developer
// sign-in): rooms, members, invitations, bookmarks and groupchat messages,
// against a recording fake of the transport.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:skylar_desktop/features/chats/data/xmpp_chat_repository.dart';
import 'package:skylar_desktop/features/chats/domain/models.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_client.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_controller.dart';

const me = 'alice@localhost';
const bob = 'bob@localhost';
const room = 'g-1@groups.localhost';

class FakeGroups implements XmppChatTransport, XmppGroupTransport {
  final controller = StreamController<XmppEvent>.broadcast();
  final calls = <String>[];
  final affiliations = <String, Map<String, String>>{};
  final bookmarkList = <Bookmark>[];
  final joined = <String, String>{};
  String? service = 'groups.localhost';

  /// Nicks the fake room refuses as taken.
  final taken = <String>{};
  int _n = 0;

  void emit(XmppEvent e) => controller.add(e);

  @override
  Stream<XmppEvent> get events => controller.stream;

  String _id(String what) {
    calls.add(what);
    return 'id${++_n}';
  }

  @override
  String sendChatMessage({required String to, required String body}) =>
      _id('message $to $body');

  @override
  void sendChatState({required String to, required String state}) =>
      _id('state $to $state');

  @override
  void sendDisplayed({required String to, required String id}) =>
      _id('displayed $to $id');

  @override
  String sendCorrection({
    required String to,
    required String replaces,
    required String body,
  }) => _id('correction $to $replaces $body');

  @override
  String sendRetraction({required String to, required String target}) =>
      _id('retraction $to $target');

  @override
  String sendReply({
    required String to,
    required String body,
    required String replyTo,
    String? replyToJid,
  }) => _id('reply $to $replyTo');

  @override
  String sendReaction({
    required String to,
    required String target,
    required List<String> emojis,
  }) => _id('reaction $to $target ${emojis.join(',')}');

  JoinedRoom _room(String r, String nick, String affiliation) => JoinedRoom(
    room: r,
    nick: nick,
    affiliation: affiliation,
    role: 'participant',
    created: false,
    joined: true,
  );

  @override
  Future<String?> mucService() async => service;

  @override
  Future<JoinedRoom> joinRoom(String r, String nick) async {
    calls.add('join $r $nick');
    if (taken.contains(nick)) throw Exception('conflict (cancel): nick taken');
    joined[r] = nick;
    return _room(r, nick, affiliations[r]?[me] ?? 'member');
  }

  @override
  Future<void> leaveRoom(String r) async {
    calls.add('leave $r');
    joined.remove(r);
  }

  @override
  List<JoinedRoom> joinedRooms() => [
    for (final e in joined.entries) _room(e.key, e.value, 'member'),
  ];

  @override
  List<Occupant> roomOccupants(String r) => const [];

  RoomConfig? created;

  @override
  Future<JoinedRoom> createRoom(
    String r,
    String nick,
    RoomConfig config,
  ) async {
    calls.add('create ${r.split('@').last} $nick ${config.name}');
    created = config;
    joined[r] = nick;
    affiliations[r] = {me: 'owner'};
    return _room(r, nick, 'owner');
  }

  @override
  Future<void> setRoomConfig(String r, RoomConfig config) async =>
      calls.add('config $r ${config.name}');

  @override
  Future<void> destroyRoom(String r, {String? reason}) async =>
      calls.add('destroy $r');

  @override
  Future<List<RoomMember>> roomMembers(String r) async => [
    for (final e in (affiliations[r] ?? const <String, String>{}).entries)
      RoomMember(jid: e.key, affiliation: e.value),
  ];

  @override
  Future<void> setRoomAffiliation(
    String r,
    String jid,
    String affiliation, {
    String? reason,
  }) async {
    calls.add('affiliation $jid $affiliation');
    final map = affiliations[r] ??= {};
    if (affiliation == 'none') {
      map.remove(jid);
    } else {
      map[jid] = affiliation;
    }
  }

  @override
  Future<String> setRoomSubject(String r, String subject) async =>
      _id('subject $subject');

  @override
  Future<String> sendDirectInvite(
    String to,
    String r, {
    String? reason,
  }) async => _id('invite $to');

  @override
  Future<void> declineRoomInvite(
    String r,
    String inviter, {
    String? reason,
  }) async => calls.add('decline $r $inviter');

  @override
  Future<List<Bookmark>> bookmarks() async => List.of(bookmarkList);

  @override
  Future<void> setBookmark(Bookmark b) async =>
      calls.add('bookmark ${b.jid} ${b.name} ${b.autojoin}');

  @override
  Future<void> removeBookmark(String r) async => calls.add('unbookmark $r');

  @override
  List<RosterItem> roster() => const [];

  final namespaces = <String>[];

  @override
  void registerPayloadNamespace(String ns) => namespaces.add(ns);

  @override
  String sendPayload({
    required String to,
    required String xml,
    StoreHint storeHint = StoreHint.none,
    bool outbox = true,
    String? fallbackBody,
    String? encryptionName,
  }) {
    final id = _id('payload $to $xml ${storeHint.name}');
    // The server's ack.
    Timer.run(() => emit(ev(XmppEventKind.acked, id: id)));
    return id;
  }
}

XmppEvent ev(
  XmppEventKind kind, {
  String? jid,
  String? id,
  String? originId,
  String? text,
  String? room,
  String? nick,
  String? realJid,
  String? affiliation,
  String? refId,
  List<String> items = const [],
  bool groupchat = false,
  bool outgoing = false,
  bool available = false,
  bool autojoin = false,
  bool resumed = false,
}) => XmppEvent(
  kind: kind,
  jid: jid,
  id: id,
  originId: originId,
  text: text,
  room: room,
  nick: nick,
  realJid: realJid,
  affiliation: affiliation,
  refId: refId,
  items: items,
  groupchat: groupchat,
  outgoing: outgoing,
  resumed: resumed,
  available: available,
  autojoin: autojoin,
);

/// A groupchat message from [nick] (real JID [real]) in [room].
XmppEvent groupMessage(
  String nick,
  String real,
  String id,
  String text, {
  bool outgoing = false,
}) => ev(
  XmppEventKind.message,
  jid: '$room/$nick',
  id: id,
  originId: id,
  text: text,
  room: room,
  nick: nick,
  realJid: real,
  groupchat: true,
  outgoing: outgoing,
);

void main() {
  late FakeGroups t;
  late XmppChatRepository repo;
  final contacts = <String>{bob};

  setUp(() {
    t = FakeGroups();
    repo = XmppChatRepository(
      transport: t,
      selfJid: me,
      groups: t,
      isContact: contacts.contains,
      leaveGrace: const Duration(milliseconds: 50),
    );
  });
  tearDown(() => repo.dispose());

  Future<void> tick() => Future<void>.delayed(const Duration(milliseconds: 5));
  Future<List<Message>> messages() => repo.watchMessages(room).first;
  Future<Chat?> chat(String id) async {
    for (final c in await repo.watchChats().first) {
      if (c.id == id) return c;
    }
    return null;
  }

  Future<void> joinRoom() async {
    t.affiliations[room] = {me: 'member', bob: 'owner'};
    t.emit(ev(XmppEventKind.roomInvite, jid: bob, room: room));
    await tick();
  }

  test('creating a group: room, subject, members, invites, bookmark', () async {
    final id = await repo.createGroup(' Team ', [bob, 'carol@localhost']);
    expect(id, matches(RegExp(r'^g-[0-9a-f]{32}@groups\.localhost$')));
    final config = t.created!;
    expect(config.membersOnly, isTrue);
    expect(config.nonAnonymous, isTrue);
    expect(config.persistent, isTrue);
    expect(config.archiving, isTrue);
    expect(config.public, isFalse);
    expect(config.allowInvites, isFalse);
    expect(t.calls, [
      'create groups.localhost alice Team',
      'subject Team',
      'bookmark $id Team true',
      'affiliation $bob member',
      'invite $bob',
      'affiliation carol@localhost member',
      'invite carol@localhost',
    ]);
    final c = (await chat(id))!;
    expect(c.kind, ChatKind.group);
    expect(c.title, 'Team');
    expect(c.memberCount, 3);
    expect(c.encrypted, isFalse);
    final g = (await repo.watchGroup(id).first)!;
    expect(g.myRole, GroupRole.owner);
    expect(g.canManage, isTrue);
    expect(g.members.first.isSelf, isTrue);
    expect([for (final m in g.members) m.jid], [me, bob, 'carol@localhost']);
  });

  test('no group service: a clear error', () async {
    t.service = null;
    expect(
      () => repo.createGroup('Team', [bob]),
      throwsA(isA<GroupException>()),
    );
  });

  test('an invitation from a contact is accepted on its own', () async {
    await joinRoom();
    expect(t.calls, ['join $room alice', 'bookmark $room null true']);
    final g = (await repo.watchGroup(room).first)!;
    expect(g.joined, isTrue);
    expect(g.myRole, GroupRole.member);
    expect(g.canManage, isFalse);
    expect(
      [for (final m in g.members) m.role],
      [GroupRole.owner, GroupRole.member],
    );
    expect(await repo.watchGroupInvites().first, isEmpty);
  });

  test('an invitation from a stranger waits for the user', () async {
    t.emit(ev(XmppEventKind.roomInvite, jid: 'eve@localhost/x', room: room));
    await tick();
    expect(t.calls, isEmpty);
    final invites = await repo.watchGroupInvites().first;
    expect(invites.single.from, 'eve@localhost');
    await repo.declineGroupInvite(room);
    expect(t.calls, ['decline $room eve@localhost']);
    expect(await repo.watchGroupInvites().first, isEmpty);

    t.emit(ev(XmppEventKind.roomInvite, jid: 'eve@localhost', room: room));
    await tick();
    await repo.acceptGroupInvite(room);
    expect(t.calls.skip(1), ['join $room alice', 'bookmark $room null true']);
  });

  test('a taken nick is retried with another one', () async {
    t.taken.add('alice');
    await joinRoom();
    expect(t.calls.first, 'join $room alice');
    expect(t.calls[1], matches(RegExp(r'^join .* alice-[0-9a-f]{4}$')));
    expect((await repo.watchGroup(room).first)!.joined, isTrue);
  });

  test(
    'plain group messages: sender, nick, own echo once, no markers',
    () async {
      await joinRoom();
      t.emit(groupMessage('bobby', bob, 'b1', 'hi all'));
      await tick();
      var list = await messages();
      expect(list.single.senderJid, bob);
      expect(list.single.senderName, 'bobby');
      expect(list.single.outgoing, isFalse);
      expect((await chat(room))!.unreadCount, 1);

      await repo.sendText(room, 'hello');
      expect(t.calls.last, 'message $room hello');
      final sentId = (await messages()).last.id;
      // The room reflects our message: shown once.
      t.emit(groupMessage('alice', me, sentId, 'hello', outgoing: true));
      await tick();
      list = await messages();
      expect([for (final m in list) m.text], ['hi all', 'hello']);

      // No read markers in groups.
      t.calls.clear();
      await repo.markRead(room);
      expect(t.calls, isEmpty);
      expect((await chat(room))!.unreadCount, 0);

      // Typing works both ways.
      repo.setTyping(room, true);
      expect(t.calls, ['state $room composing']);
      t.emit(
        ev(
          XmppEventKind.chatState,
          jid: '$room/bobby',
          text: 'composing',
          room: room,
          nick: 'bobby',
          realJid: bob,
          groupchat: true,
        ),
      );
      await tick();
      expect((await chat(room))!.typing, isTrue);
    },
  );

  test('only the sender edits or deletes a group message', () async {
    await joinRoom();
    await repo.sendText(room, 'mine');
    final mine = (await messages()).single.id;
    t.emit(groupMessage('bobby', bob, 'b1', 'his'));
    await tick();
    XmppEvent action(XmppEventKind kind, String target, {String? text}) => ev(
      kind,
      jid: '$room/bobby',
      room: room,
      nick: 'bobby',
      realJid: bob,
      refId: target,
      text: text,
      groupchat: true,
    );
    t.emit(action(XmppEventKind.correction, mine, text: 'hijacked'));
    t.emit(action(XmppEventKind.retraction, mine));
    t.emit(action(XmppEventKind.correction, 'b1', text: 'his, fixed'));
    await tick();
    var list = await messages();
    expect(list.first.text, 'mine');
    expect(list.first.deleted, isFalse);
    expect(list.last.text, 'his, fixed');
    expect(list.last.edited, isTrue);

    t.emit(action(XmppEventKind.retraction, 'b1'));
    await tick();
    list = await messages();
    expect(list.last.deleted, isTrue);
  });

  test('removed from the group: read-only, bookmark dropped', () async {
    await joinRoom();
    t.calls.clear();
    t.emit(ev(XmppEventKind.roomLeft, room: room, text: 'affiliation'));
    await tick();
    final g = (await repo.watchGroup(room).first)!;
    expect(g.removed, isTrue);
    expect(g.joined, isFalse);
    expect(g.myRole, isNull);
    expect(t.calls, ['unbookmark $room']);
    await repo.sendText(room, 'still here?');
    final m = (await messages()).single;
    expect(m.status, MessageStatus.failed);
    expect(m.error, contains('no longer in this group'));
    expect(t.calls, ['unbookmark $room']); // nothing sent
    // The server reports the bookmark's removal to this device too: the
    // chat stays, read-only.
    t.emit(ev(XmppEventKind.bookmarkRemoved, room: room));
    await tick();
    expect((await repo.watchGroup(room).first)?.removed, isTrue);
    expect(await chat(room), isNotNull);
  });

  test('members follow occupant and affiliation events', () async {
    await joinRoom();
    t.emit(
      ev(
        XmppEventKind.occupant,
        jid: '$room/carol',
        room: room,
        nick: 'carol',
        realJid: 'carol@localhost/desk',
        affiliation: 'member',
        available: true,
      ),
    );
    await tick();
    var g = (await repo.watchGroup(room).first)!;
    expect(g.members.map((m) => m.jid), contains('carol@localhost'));
    expect(
      g.members.firstWhere((m) => m.jid == 'carol@localhost').online,
      isTrue,
    );
    expect((await chat(room))!.memberCount, 3);
    t.emit(
      ev(
        XmppEventKind.roomAffiliation,
        room: room,
        realJid: 'carol@localhost',
        affiliation: 'none',
      ),
    );
    await tick();
    g = (await repo.watchGroup(room).first)!;
    expect(g.members.map((m) => m.jid), isNot(contains('carol@localhost')));

    t.emit(ev(XmppEventKind.roomSubject, room: room, text: 'Renamed'));
    await tick();
    expect((await chat(room))!.title, 'Renamed');
  });

  test('leaving: announcement, bookmark and room, on every device', () async {
    expect(t.namespaces, [XmppChatRepository.groupNamespace]);
    await joinRoom();
    t.calls.clear();
    await repo.leaveGroup(room);
    // A member can't give up their own membership: no affiliation change,
    // an archived announcement instead.
    expect(t.calls, [
      'payload $room <left xmlns="urn:skylar:group:0"/> store',
      'unbookmark $room',
      'leave $room',
    ]);
    expect(await chat(room), isNull);

    // Another device of ours left: the bookmark's removal reaches us.
    await joinRoom();
    expect(await chat(room), isNotNull);
    t.emit(ev(XmppEventKind.bookmarkRemoved, room: room));
    await tick();
    expect(await chat(room), isNull);
  });

  test('after signing in, bookmarked groups are joined', () async {
    t.bookmarkList.addAll([
      const Bookmark(jid: room, name: 'Team', autojoin: true),
      const Bookmark(jid: 'g-2@groups.localhost', autojoin: false),
    ]);
    t.emit(ev(XmppEventKind.online, jid: '$me/desk'));
    await tick();
    expect(t.calls, ['join $room alice']);
    expect((await chat(room))!.title, 'Team');
    // A resumed session is still in its rooms.
    t.calls.clear();
    t.emit(ev(XmppEventKind.online, jid: '$me/desk', resumed: true));
    await tick();
    expect(t.calls, isEmpty);
    // A bookmark added on another device joins here too.
    t.emit(
      ev(
        XmppEventKind.bookmark,
        room: 'g-3@groups.localhost',
        text: 'Other',
        autojoin: true,
      ),
    );
    await tick();
    expect(t.calls, ['join g-3@groups.localhost alice']);
  });

  group('a member leaving', () {
    XmppEvent occupant(
      String nick,
      String real, {
      required bool available,
      String inRoom = room,
    }) => ev(
      XmppEventKind.occupant,
      jid: '$inRoom/$nick',
      room: inRoom,
      nick: nick,
      realJid: '$real/desk',
      affiliation: 'member',
      available: available,
    );

    XmppEvent leftPayload(
      String nick,
      String? real, {
      String id = 'l1',
      bool outgoing = false,
      int? archivedAt,
      String xml = '<left xmlns="urn:skylar:group:0"/>',
      String inRoom = room,
    }) => XmppEvent(
      kind: XmppEventKind.payload,
      jid: '$inRoom/$nick',
      id: id,
      originId: id,
      text: xml,
      namespace: XmppChatRepository.groupNamespace,
      room: inRoom,
      nick: nick,
      realJid: real,
      groupchat: true,
      outgoing: outgoing,
      timestampMs: archivedAt == null ? null : BigInt.from(archivedAt),
      resumed: false,
      available: false,
    );

    const carol = 'carol@localhost';

    /// We own the room; Carol is a member in it.
    Future<void> ownRoomWithCarol() async {
      await repo.createGroup('Team', [carol]);
      final id = (await repo.watchChats().first).single.id;
      expect(id, startsWith('g-'));
    }

    String ownRoom() => t.joined.keys.single;

    test(
      'live: the line once she is gone, then the owner removes her',
      () async {
        await ownRoomWithCarol();
        final r = ownRoom();
        t.emit(occupant('carol', carol, available: true, inRoom: r));
        await tick();
        t.calls.clear();
        // She announces, then leaves.
        t.emit(leftPayload('carol', '$carol/desk', inRoom: r));
        await tick();
        expect(await repo.watchMessages(r).first, isEmpty); // still there
        t.emit(occupant('carol', carol, available: false, inRoom: r));
        await tick();
        final line = (await repo.watchMessages(r).first).single;
        expect(line.groupEvent, GroupEvent.memberLeft);
        expect(line.senderJid, carol);
        expect(line.senderName, 'carol');
        expect(line.text, 'carol left the group');
        expect((await chat(r))!.unreadCount, 0);
        expect(t.calls, ['affiliation $carol none']);
        final g = (await repo.watchGroup(r).first)!;
        expect([for (final m in g.members) m.jid], [me]);
        expect((await chat(r))!.memberCount, 1);
        // The same announcement again (catch-up): no second line.
        t.emit(leftPayload('carol', carol, archivedAt: 1, inRoom: r));
        await tick();
        expect(await repo.watchMessages(r).first, hasLength(1));
      },
    );

    test('from the archive while she is away: removed at once', () async {
      await ownRoomWithCarol();
      final r = ownRoom();
      t.calls.clear();
      t.emit(leftPayload('carol', carol, archivedAt: 1000, inRoom: r));
      await tick();
      final line = (await repo.watchMessages(r).first).single;
      expect(line.sentAt, DateTime.fromMillisecondsSinceEpoch(1000));
      expect(t.calls, ['affiliation $carol none']);
    });

    test('an old announcement of someone who came back is dropped', () async {
      await ownRoomWithCarol();
      final r = ownRoom();
      t.emit(occupant('carol', carol, available: true, inRoom: r));
      await tick();
      t.calls.clear();
      t.emit(leftPayload('carol', carol, archivedAt: 1000, inRoom: r));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      t.emit(occupant('carol', carol, available: false, inRoom: r));
      await tick();
      expect(await repo.watchMessages(r).first, isEmpty);
      expect(t.calls, isEmpty);
    });

    test('only the sender the room reports counts, never a nick', () async {
      await ownRoomWithCarol();
      final r = ownRoom();
      t.calls.clear();
      // No real JID: dropped. Our own reflection: dropped. Another payload
      // in the namespace: ignored.
      t.emit(leftPayload('carol', null, inRoom: r));
      t.emit(leftPayload('alice', me, outgoing: true, inRoom: r));
      t.emit(
        leftPayload(
          'carol',
          carol,
          xml: '<lefty xmlns="urn:skylar:group:0"/>',
          inRoom: r,
        ),
      );
      await tick();
      expect(await repo.watchMessages(r).first, isEmpty);
      expect(t.calls, isEmpty);
      // Bob posing with nick "carol": it is Bob who left, not Carol.
      t.emit(leftPayload('carol', bob, id: 'l9', inRoom: r));
      await tick();
      expect((await repo.watchMessages(r).first).single.senderJid, bob);
      // Bob isn't a member: nothing to remove; Carol stays.
      expect(t.calls, isEmpty);
      expect(t.affiliations[r]![carol], 'member');
    });

    test('a member sees the line but removes nobody', () async {
      await joinRoom(); // bob owns it, we are a member
      t.emit(occupant('carol', carol, available: true));
      t.affiliations[room]![carol] = 'member';
      await tick();
      t.calls.clear();
      t.emit(leftPayload('carol', carol));
      t.emit(occupant('carol', carol, available: false));
      await tick();
      expect((await messages()).single.groupEvent, GroupEvent.memberLeft);
      expect(t.calls, isEmpty);
      // Added again by the owner: listed again.
      t.emit(
        ev(
          XmppEventKind.roomAffiliation,
          room: room,
          realJid: carol,
          affiliation: 'none',
        ),
      );
      t.emit(
        ev(
          XmppEventKind.roomAffiliation,
          room: room,
          realJid: carol,
          affiliation: 'member',
        ),
      );
      await tick();
      expect([
        for (final m in (await repo.watchGroup(room).first)!.members) m.jid,
      ], contains(carol));
    });

    test('the last owner makes another member owner first', () async {
      await repo.createGroup('Team', [carol, bob]);
      final r = ownRoom();
      t.affiliations[r]![bob] = 'admin';
      t.calls.clear();
      await repo.leaveGroup(r);
      expect(t.calls, [
        'affiliation $bob owner',
        'payload $r <left xmlns="urn:skylar:group:0"/> store',
        'unbookmark $r',
        'leave $r',
      ]);
      // We stay owner (XEP-0045 keeps an owner's affiliation).
      expect(t.affiliations[r]![me], 'owner');
    });

    test('an owner with another owner just leaves', () async {
      await repo.createGroup('Team', [carol]);
      final r = ownRoom();
      t.affiliations[r]![bob] = 'owner';
      t.calls.clear();
      await repo.leaveGroup(r);
      expect(t.calls.first, startsWith('payload $r'));
    });
  });
}
