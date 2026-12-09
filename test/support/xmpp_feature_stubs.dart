import 'package:skylar_desktop/features/xmpp/xmpp_client.dart';

/// In-memory stand-ins for the [XmppClient] calls beyond messaging (roster,
/// presence, profiles, blocking, archive, edits, discovery, upload), shared
/// by the test fakes. Every call is recorded in [featureCalls].
mixin XmppFeatureStubs {
  final featureCalls = <String>[];
  List<RosterItem> rosterItems = [];
  final blocked = <String>[];
  VCard vcard = const VCard();
  bool? clientActive;
  int _ids = 0;

  String _id(String what) {
    featureCalls.add(what);
    return '$what-${++_ids}';
  }

  List<RosterItem> roster() => rosterItems;

  Future<void> setRosterItem(
    String jid, {
    String? name,
    List<String> groups = const [],
  }) async {
    featureCalls.add('setRosterItem $jid');
    rosterItems = [
      ...rosterItems.where((i) => i.jid != jid),
      RosterItem(
        jid: jid,
        name: name,
        subscription: 'none',
        pending: false,
        groups: groups,
        approved: false,
      ),
    ];
  }

  Future<void> removeRosterItem(String jid) async {
    featureCalls.add('removeRosterItem $jid');
    rosterItems = rosterItems.where((i) => i.jid != jid).toList();
  }

  void subscribe(String jid) => featureCalls.add('subscribe $jid');

  void unsubscribe(String jid) => featureCalls.add('unsubscribe $jid');

  void approveSubscription(String jid) => featureCalls.add('approve $jid');

  void denySubscription(String jid) => featureCalls.add('deny $jid');

  void setPresence(PresenceShow show, {String? status, int priority = 0}) =>
      featureCalls.add('presence ${show.name} $status $priority');

  void setClientActive(bool active) {
    featureCalls.add('clientActive $active');
    clientActive = active;
  }

  Future<LastActivity> lastActivity(String jid) async =>
      LastActivity(seconds: BigInt.zero);

  Future<VCard> getVcard([String? jid]) async => vcard;

  Future<void> setVcard(VCard card) async => vcard = card;

  Future<List<String>> blocklist() async => List.of(blocked);

  Future<void> block(List<String> jids) async => blocked.addAll(jids);

  Future<void> unblock(List<String> jids) async =>
      jids.isEmpty ? blocked.clear() : blocked.removeWhere(jids.contains);

  Future<MamPage> mamQuery(MamQuery query) async =>
      const MamPage(queryId: 'q', complete: true, messages: []);

  Future<MamPage> catchUp({String? afterId, int limit = 0}) async =>
      const MamPage(queryId: 'q', complete: true, messages: []);

  String sendCorrection({
    required String to,
    required String replaces,
    required String body,
  }) => _id('correction');

  String sendRetraction({required String to, required String target}) =>
      _id('retraction');

  String sendReply({
    required String to,
    required String body,
    required String replyTo,
    String? replyToJid,
  }) => _id('reply');

  String sendReaction({
    required String to,
    required String target,
    required List<String> emojis,
  }) => _id('reaction');

  Future<DiscoInfo> discoInfo({String? jid, String? node}) async =>
      const DiscoInfo(identities: [], features: [], extensions: []);

  Future<List<DiscoItem>> discoItems({String? jid, String? node}) async =>
      const [];

  Future<UploadService?> uploadService() async => null;

  Future<UploadSlot> requestUploadSlot({
    required String filename,
    required int size,
    String? contentType,
  }) async => throw StateError('no upload service');

  // --- Group chats -----------------------------------------------------------

  /// Rooms joined, by room JID → our nick.
  final joined = <String, String>{};

  /// Affiliations per room: JID → affiliation.
  final affiliations = <String, Map<String, String>>{};
  final bookmarkList = <Bookmark>[];

  /// Room archive pages handed out by [roomCatchUp], per room.
  final roomArchive = <String, List<XmppEvent>>{};

  JoinedRoom _room(String room, String nick, {bool created = false}) =>
      JoinedRoom(
        room: room,
        nick: nick,
        affiliation: affiliations[room]?['self'] ?? 'member',
        role: 'participant',
        created: created,
        joined: true,
      );

  Future<String?> mucService() async => 'conference.localhost';

  Future<JoinedRoom> joinRoom(String room, String nick) async {
    featureCalls.add('joinRoom $room $nick');
    joined[room] = nick;
    return _room(room, nick);
  }

  Future<void> leaveRoom(String room) async {
    featureCalls.add('leaveRoom $room');
    joined.remove(room);
  }

  List<JoinedRoom> joinedRooms() => [
    for (final e in joined.entries) _room(e.key, e.value),
  ];

  List<Occupant> roomOccupants(String room) => const [];

  Future<JoinedRoom> createRoom(
    String room,
    String nick,
    RoomConfig config,
  ) async {
    featureCalls.add('createRoom $room ${config.name}');
    joined[room] = nick;
    (affiliations[room] ??= {})['self'] = 'owner';
    return _room(room, nick, created: true);
  }

  Future<void> setRoomConfig(String room, RoomConfig config) async =>
      featureCalls.add('setRoomConfig $room ${config.name}');

  Future<void> destroyRoom(String room, {String? reason}) async =>
      featureCalls.add('destroyRoom $room');

  Future<List<RoomMember>> roomMembers(String room) async => [
    for (final e in (affiliations[room] ?? const <String, String>{}).entries)
      if (e.key != 'self') RoomMember(jid: e.key, affiliation: e.value),
  ];

  Future<void> setRoomAffiliation(
    String room,
    String jid,
    String affiliation, {
    String? reason,
  }) async {
    featureCalls.add('affiliation $room $jid $affiliation');
    final map = affiliations[room] ??= {};
    if (affiliation == 'none') {
      map.remove(jid);
    } else {
      map[jid] = affiliation;
    }
  }

  Future<String> setRoomSubject(String room, String subject) async =>
      _id('subject $room $subject');

  Future<String> inviteToRoom(
    String room,
    String jid, {
    String? reason,
  }) async => _id('invite $room $jid');

  Future<String> sendDirectInvite(
    String to,
    String room, {
    String? reason,
  }) async => _id('directInvite $to $room');

  Future<void> declineRoomInvite(
    String room,
    String inviter, {
    String? reason,
  }) async => featureCalls.add('decline $room $inviter');

  Future<MamPage> roomMamQuery(String room, MamQuery query) async {
    featureCalls.add('roomMamQuery $room ${query.max}');
    final messages = roomArchive[room] ?? const <XmppEvent>[];
    return MamPage(
      queryId: 'q',
      complete: true,
      messages: messages,
      last: messages.isEmpty ? null : messages.last.stanzaId,
    );
  }

  Future<MamPage> roomCatchUp(
    String room, {
    String? afterId,
    int limit = 0,
  }) async {
    featureCalls.add('roomCatchUp $room ${afterId ?? '-'}');
    final messages = roomArchive[room] ?? const <XmppEvent>[];
    return MamPage(
      queryId: 'q',
      complete: true,
      messages: messages,
      last: messages.isEmpty ? null : messages.last.stanzaId,
    );
  }

  Future<List<Bookmark>> bookmarks() async => List.of(bookmarkList);

  Future<void> setBookmark(Bookmark bookmark) async {
    featureCalls.add('setBookmark ${bookmark.jid}');
    bookmarkList
      ..removeWhere((b) => b.jid == bookmark.jid)
      ..add(bookmark);
  }

  Future<void> removeBookmark(String room) async {
    featureCalls.add('removeBookmark $room');
    bookmarkList.removeWhere((b) => b.jid == room);
  }
}
