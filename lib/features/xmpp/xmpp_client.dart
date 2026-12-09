import '../../src/rust/api/xmpp.dart' as rust;

export '../../src/rust/api/xmpp.dart'
    show
        Bookmark,
        DiscoIdentity,
        DiscoInfo,
        DiscoItem,
        JoinedRoom,
        LastActivity,
        MamPage,
        MamQuery,
        Occupant,
        OutboxEntry,
        PayloadOptions,
        PresenceShow,
        RoomConfig,
        RoomMember,
        RosterItem,
        StoreHint,
        UploadHeader,
        UploadService,
        UploadSlot,
        VCard,
        XmppConfig,
        XmppEvent,
        XmppEventKind;

/// The XMPP connection as the app sees it. [RustXmppClient] is the real one
/// (skylar-xmpp-core through rust/skylar_bridge); tests substitute a fake.
abstract interface class XmppClient {
  /// Starts connecting. Call once.
  Stream<rust.XmppEvent> events();

  /// Plain-text chat message. Returns its id; progress arrives as `acked`,
  /// `delivered` and `displayed` events with that id. It stays in the
  /// outbox until the server acks it.
  String sendMessage({required String to, required String body});

  /// Custom payload: [xml] is one element in the app's own namespace, sent
  /// in a message to a bare or full JID. Returns the message id. Throws
  /// when the XML is invalid or uses a namespace the core manages.
  ///
  /// [fallbackBody] adds a fixed plain `<body>` for other clients (it must
  /// say nothing about the content); [encryptionName] adds the XEP-0380
  /// `<encryption>` element naming the payload's namespace. Without them
  /// the message is body-less.
  String sendPayload({
    required String to,
    required String xml,
    rust.StoreHint storeHint = rust.StoreHint.none,
    bool outbox = true,
    String? fallbackBody,
    String? encryptionName,
  });

  /// Delivers payloads in [ns] as `payload` events from now on.
  void registerPayloadNamespace(String ns);

  /// Call signal (ring, accept, decline, cancel, hang-up). [payload] arrives
  /// unchanged as the `text` of a `callSignal` event. Returns its id.
  String sendCallSignal({required String to, required String payload});

  /// XEP-0085: `composing`, `paused`, `active`, `inactive` or `gone`.
  void sendChatState({required String to, required String state});

  /// XEP-0333 read marker for message [id] and everything before it.
  void sendDisplayed({required String to, required String id});

  /// Server round trip in milliseconds.
  Future<int> ping();

  /// The OS reported a network change: retry at once when offline, or check
  /// the link and reconnect if it is dead.
  void reconnectNow();

  /// Unacked outgoing messages (changes arrive as `outboxChanged`).
  List<rust.OutboxEntry> outbox();

  /// Unacked messages from a previous run; call before [events].
  void restoreOutbox(List<rust.OutboxEntry> entries);

  // --- Roster and subscriptions (RFC 6121) ---

  /// The roster as last fetched (`rosterLoaded`) and updated by pushes
  /// (`rosterItem`).
  List<rust.RosterItem> roster();

  /// Adds [jid] to the roster or updates its name and groups.
  Future<void> setRosterItem(
    String jid, {
    String? name,
    List<String> groups = const [],
  });

  /// Removes [jid] from the roster, cancelling both subscriptions.
  Future<void> removeRosterItem(String jid);

  /// Asks to see [jid]'s presence; the answer arrives as `subscribed` or
  /// `unsubscribed`.
  void subscribe(String jid);

  void unsubscribe(String jid);

  /// Answers a `subscriptionRequest` with yes (or pre-approves [jid]).
  void approveSubscription(String jid);

  /// Answers a `subscriptionRequest` with no, or stops [jid] seeing us.
  void denySubscription(String jid);

  // --- Presence ---

  /// Our presence for every contact; kept for later sessions.
  void setPresence(rust.PresenceShow show, {String? status, int priority = 0});

  /// XEP-0352: false while the app is in the background.
  void setClientActive(bool active);

  /// XEP-0012: how long ago [jid] (bare) went offline, or a device's idle
  /// time (full JID).
  Future<rust.LastActivity> lastActivity(String jid);

  // --- Profiles (vCard-temp, XEP-0153 avatars) ---

  /// The vCard of [jid] (bare), or ours when null.
  Future<rust.VCard> getVcard([String? jid]);

  /// Updates our name, nickname and avatar; other vCard fields are kept.
  Future<void> setVcard(rust.VCard card);

  // --- Blocking (XEP-0191) ---

  Future<List<String>> blocklist();

  Future<void> block(List<String> jids);

  /// An empty list unblocks everyone.
  Future<void> unblock(List<String> jids);

  // --- Archive (XEP-0313) ---

  /// One page of the archive, oldest first.
  Future<rust.MamPage> mamQuery(rust.MamQuery query);

  /// Everything archived after [afterId] (the last stored `stanzaId`), up
  /// to [limit] messages (0: 1,000).
  Future<rust.MamPage> catchUp({String? afterId, int limit = 0});

  // --- Corrections, retractions, replies, reactions ---

  /// XEP-0308. Returns the correction's id.
  String sendCorrection({
    required String to,
    required String replaces,
    required String body,
  });

  /// XEP-0424. Returns the retraction's id.
  String sendRetraction({required String to, required String target});

  /// XEP-0461. Returns the reply's id.
  String sendReply({
    required String to,
    required String body,
    required String replyTo,
    String? replyToJid,
  });

  /// XEP-0444: the full set of our reactions to [target] (empty removes
  /// them). Returns the message id.
  String sendReaction({
    required String to,
    required String target,
    required List<String> emojis,
  });

  // --- Discovery and upload ---

  /// What [jid] (our server when null) is and supports.
  Future<rust.DiscoInfo> discoInfo({String? jid, String? node});

  Future<List<rust.DiscoItem>> discoItems({String? jid, String? node});

  /// The server's HTTP upload service, or null.
  Future<rust.UploadService?> uploadService();

  /// An XEP-0363 slot: PUT the (encrypted) file to `putUrl` with the slot's
  /// headers, then share `getUrl`.
  Future<rust.UploadSlot> requestUploadSlot({
    required String filename,
    required int size,
    String? contentType,
  });

  // --- Group chats (XEP-0045, XEP-0249) and bookmarks (XEP-0402) ---
  // Messages, payloads, corrections, reactions and chat states sent to the
  // bare JID of a joined room go to the room as `groupchat`.

  /// The server's group chat service, or null.
  Future<String?> mucService();

  /// Joins [room] as [nick]; completes when the room confirms. Rejoined
  /// automatically after every fresh session until [leaveRoom].
  Future<rust.JoinedRoom> joinRoom(String room, String nick);

  /// Leaves [room] (`roomLeft` follows); it is not rejoined.
  Future<void> leaveRoom(String room);

  /// The rooms we are in or joining.
  List<rust.JoinedRoom> joinedRooms();

  /// Who is in [room] now, ourselves included.
  List<rust.Occupant> roomOccupants(String room);

  /// Creates and joins [room], then applies [config]. Throws when the room
  /// exists already.
  Future<rust.JoinedRoom> createRoom(
    String room,
    String nick,
    rust.RoomConfig config,
  );

  /// Changes the settings [config] sets (owners only).
  Future<void> setRoomConfig(String room, rust.RoomConfig config);

  /// Destroys [room] (owners only).
  Future<void> destroyRoom(String room, {String? reason});

  /// Owners, admins and members of [room].
  Future<List<rust.RoomMember>> roomMembers(String room);

  /// `member` adds [jid], `none` removes them, `admin`/`owner` promote.
  Future<void> setRoomAffiliation(
    String room,
    String jid,
    String affiliation, {
    String? reason,
  });

  /// Sets the room's subject. Returns the message id.
  Future<String> setRoomSubject(String room, String subject);

  /// Invites [jid] through the room (XEP-0045). Returns the message id.
  Future<String> inviteToRoom(String room, String jid, {String? reason});

  /// Invites [to] directly (XEP-0249), stored if they are offline.
  Future<String> sendDirectInvite(String to, String room, {String? reason});

  /// Declines a mediated invitation from [inviter].
  Future<void> declineRoomInvite(String room, String inviter, {String? reason});

  /// One page of [room]'s archive, oldest first.
  Future<rust.MamPage> roomMamQuery(String room, rust.MamQuery query);

  /// Everything in [room]'s archive after [afterId], like [catchUp].
  Future<rust.MamPage> roomCatchUp(
    String room, {
    String? afterId,
    int limit = 0,
  });

  Future<List<rust.Bookmark>> bookmarks();

  Future<void> setBookmark(rust.Bookmark bookmark);

  Future<void> removeBookmark(String room);

  void close();
}

typedef XmppClientFactory = XmppClient Function(rust.XmppConfig config);

class RustXmppClient implements XmppClient {
  RustXmppClient(rust.XmppConfig config)
    : _session = rust.XmppSession(config: config);

  final rust.XmppSession _session;

  @override
  Stream<rust.XmppEvent> events() => _session.events();

  @override
  String sendMessage({required String to, required String body}) =>
      _session.sendMessage(to: to, body: body);

  @override
  String sendPayload({
    required String to,
    required String xml,
    rust.StoreHint storeHint = rust.StoreHint.none,
    bool outbox = true,
    String? fallbackBody,
    String? encryptionName,
  }) => _session.sendPayload(
    to: to,
    xml: xml,
    options: rust.PayloadOptions(
      storeHint: storeHint,
      outbox: outbox,
      fallbackBody: fallbackBody,
      encryptionName: encryptionName,
    ),
  );

  @override
  void registerPayloadNamespace(String ns) =>
      _session.registerPayloadNamespace(ns: ns);

  @override
  String sendCallSignal({required String to, required String payload}) =>
      _session.sendCallSignal(to: to, payload: payload);

  @override
  void sendChatState({required String to, required String state}) =>
      _session.sendChatState(to: to, state: state);

  @override
  void sendDisplayed({required String to, required String id}) =>
      _session.sendDisplayed(to: to, id: id);

  @override
  Future<int> ping() async => (await _session.ping()).toInt();

  @override
  void reconnectNow() => _session.reconnectNow();

  @override
  List<rust.OutboxEntry> outbox() => _session.outbox();

  @override
  void restoreOutbox(List<rust.OutboxEntry> entries) =>
      _session.restoreOutbox(entries: entries);

  @override
  List<rust.RosterItem> roster() => _session.roster();

  @override
  Future<void> setRosterItem(
    String jid, {
    String? name,
    List<String> groups = const [],
  }) => _session.setRosterItem(jid: jid, name: name, groups: groups);

  @override
  Future<void> removeRosterItem(String jid) =>
      _session.removeRosterItem(jid: jid);

  @override
  void subscribe(String jid) => _session.subscribe(jid: jid);

  @override
  void unsubscribe(String jid) => _session.unsubscribe(jid: jid);

  @override
  void approveSubscription(String jid) =>
      _session.approveSubscription(jid: jid);

  @override
  void denySubscription(String jid) => _session.denySubscription(jid: jid);

  @override
  void setPresence(
    rust.PresenceShow show, {
    String? status,
    int priority = 0,
  }) => _session.setPresence(show_: show, status: status, priority: priority);

  @override
  void setClientActive(bool active) => _session.setClientActive(active: active);

  @override
  Future<rust.LastActivity> lastActivity(String jid) =>
      _session.lastActivity(jid: jid);

  @override
  Future<rust.VCard> getVcard([String? jid]) => _session.getVcard(jid: jid);

  @override
  Future<void> setVcard(rust.VCard card) => _session.setVcard(card: card);

  @override
  Future<List<String>> blocklist() => _session.blocklist();

  @override
  Future<void> block(List<String> jids) => _session.block(jids: jids);

  @override
  Future<void> unblock(List<String> jids) => _session.unblock(jids: jids);

  @override
  Future<rust.MamPage> mamQuery(rust.MamQuery query) =>
      _session.mamQuery(query: query);

  @override
  Future<rust.MamPage> catchUp({String? afterId, int limit = 0}) =>
      _session.catchUp(afterId: afterId, limit: limit);

  @override
  String sendCorrection({
    required String to,
    required String replaces,
    required String body,
  }) => _session.sendCorrection(to: to, replaces: replaces, body: body);

  @override
  String sendRetraction({required String to, required String target}) =>
      _session.sendRetraction(to: to, target: target);

  @override
  String sendReply({
    required String to,
    required String body,
    required String replyTo,
    String? replyToJid,
  }) => _session.sendReply(
    to: to,
    body: body,
    replyTo: replyTo,
    replyToJid: replyToJid,
  );

  @override
  String sendReaction({
    required String to,
    required String target,
    required List<String> emojis,
  }) => _session.sendReaction(to: to, target: target, emojis: emojis);

  @override
  Future<rust.DiscoInfo> discoInfo({String? jid, String? node}) =>
      _session.discoInfo(jid: jid, node: node);

  @override
  Future<List<rust.DiscoItem>> discoItems({String? jid, String? node}) =>
      _session.discoItems(jid: jid, node: node);

  @override
  Future<rust.UploadService?> uploadService() => _session.uploadService();

  @override
  Future<rust.UploadSlot> requestUploadSlot({
    required String filename,
    required int size,
    String? contentType,
  }) => _session.requestUploadSlot(
    filename: filename,
    size: BigInt.from(size),
    contentType: contentType,
  );

  @override
  Future<String?> mucService() => _session.mucService();

  @override
  Future<rust.JoinedRoom> joinRoom(String room, String nick) =>
      _session.joinRoom(room: room, nick: nick);

  @override
  Future<void> leaveRoom(String room) => _session.leaveRoom(room: room);

  @override
  List<rust.JoinedRoom> joinedRooms() => _session.joinedRooms();

  @override
  List<rust.Occupant> roomOccupants(String room) =>
      _session.roomOccupants(room: room);

  @override
  Future<rust.JoinedRoom> createRoom(
    String room,
    String nick,
    rust.RoomConfig config,
  ) => _session.createRoom(room: room, nick: nick, config: config);

  @override
  Future<void> setRoomConfig(String room, rust.RoomConfig config) =>
      _session.setRoomConfig(room: room, config: config);

  @override
  Future<void> destroyRoom(String room, {String? reason}) =>
      _session.destroyRoom(room: room, reason: reason);

  @override
  Future<List<rust.RoomMember>> roomMembers(String room) =>
      _session.roomMembers(room: room);

  @override
  Future<void> setRoomAffiliation(
    String room,
    String jid,
    String affiliation, {
    String? reason,
  }) => _session.setRoomAffiliation(
    room: room,
    jid: jid,
    affiliation: affiliation,
    reason: reason,
  );

  @override
  Future<String> setRoomSubject(String room, String subject) =>
      _session.setRoomSubject(room: room, subject: subject);

  @override
  Future<String> inviteToRoom(String room, String jid, {String? reason}) =>
      _session.inviteToRoom(room: room, jid: jid, reason: reason);

  @override
  Future<String> sendDirectInvite(String to, String room, {String? reason}) =>
      _session.sendDirectInvite(to: to, room: room, reason: reason);

  @override
  Future<void> declineRoomInvite(
    String room,
    String inviter, {
    String? reason,
  }) =>
      _session.declineRoomInvite(room: room, inviter: inviter, reason: reason);

  @override
  Future<rust.MamPage> roomMamQuery(String room, rust.MamQuery query) =>
      _session.roomMamQuery(room: room, query: query);

  @override
  Future<rust.MamPage> roomCatchUp(
    String room, {
    String? afterId,
    int limit = 0,
  }) => _session.roomCatchUp(room: room, afterId: afterId, limit: limit);

  @override
  Future<List<rust.Bookmark>> bookmarks() => _session.bookmarks();

  @override
  Future<void> setBookmark(rust.Bookmark bookmark) =>
      _session.setBookmark(bookmark: bookmark);

  @override
  Future<void> removeBookmark(String room) =>
      _session.removeBookmark(room: room);

  @override
  void close() => _session.close();
}
