// An in-memory XMPP "server" for encrypted chat tests through the real
// Rust core: one XEP-0045 room service that routes groupchat payloads to
// the room's occupants (the sender's device too, as the room reflects
// it), direct payloads by bare JID, invitations and bookmarks, and one
// Device (E2eeService, E2eeMessenger, chat repository) per device.
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:skylar_desktop/features/chats/data/xmpp_chat_repository.dart';
import 'package:skylar_desktop/features/chats/domain/models.dart';
import 'package:skylar_desktop/features/e2ee/application/e2ee_messenger.dart';
import 'package:skylar_desktop/features/e2ee/application/e2ee_service.dart';
import 'package:skylar_desktop/features/e2ee/data/e2ee_store.dart';
import 'package:skylar_desktop/features/e2ee/data/envelope_xml.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_client.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_controller.dart';

import 'rust_e2ee.dart';

const muc = 'groups.localhost';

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
    // Like ejabberd, the room refuses messages from non-occupants.
    final nick = room.occupants.entries
        .where((e) => identical(e.value, s.from))
        .firstOrNull
        ?.key;
    if (nick == null) return;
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

  /// Affiliation changes this device made: "user: jid affiliation".
  final affiliationChanges = <String>[];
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
    // The XMPP core refuses larger payloads (MAX_PAYLOAD_BYTES).
    if (xml.length > E2eeMessenger.maxPayloadBytes) {
      throw Exception(
        'payload is ${xml.length} bytes; the limit is '
        '${E2eeMessenger.maxPayloadBytes}',
      );
    }
    final sent = Sent(this, to, '$device-s${++_n}', xml, storeHint);
    server.stanzas.add(sent);
    Timer.run(() => server.deliver(sent));
    // The server's ack (XEP-0198).
    Timer.run(
      () => add(
        XmppEvent(
          kind: XmppEventKind.acked,
          id: sent.id,
          resumed: false,
          available: false,
        ),
      ),
    );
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
    final r = server.rooms[room];
    if (r == null) return;
    final mine = [
      for (final e in r.occupants.entries)
        if (identical(e.value, this)) e.key,
    ];
    r.occupants.removeWhere((_, d) => identical(d, this));
    for (final nick in mine) {
      for (final d in r.occupants.values.toSet()) {
        d.add(
          XmppEvent(
            kind: XmppEventKind.occupant,
            jid: '$room/$nick',
            room: room,
            nick: nick,
            realJid: user,
            affiliation: r.affiliations[user],
            role: 'none',
            resumed: false,
            available: false,
          ),
        );
      }
    }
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
    // As in ejabberd: only owners and admins change affiliations (a member
    // can't even give up their own).
    if (!const {'owner', 'admin'}.contains(r.affiliations[user])) {
      throw Exception('not-allowed (cancel)');
    }
    affiliationChanges.add('$user: $jid $affiliation');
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
      leaveGrace: const Duration(milliseconds: 300),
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
  Duration timeout = const Duration(seconds: 10),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!await check()) {
    if (DateTime.now().isAfter(deadline)) fail('timed out waiting: $reason');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

/// Lets queued timers and decrypts run.
Future<void> settle() =>
    Future<void>.delayed(const Duration(milliseconds: 300));

/// The envelope bytes inside a `<skylar-enc>` element.
Uint8List envelopeOf(String xml) =>
    EnvelopeXml.fromText(xml.replaceAll(RegExp(r'<[^>]*>'), ''))!;
