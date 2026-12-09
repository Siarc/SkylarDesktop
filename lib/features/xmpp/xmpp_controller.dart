import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/config/dev_config.dart';
import 'archive_cursor_store.dart';
import 'outbox_store.dart';
import 'xmpp_client.dart';

sealed class XmppState {
  const XmppState();
}

class XmppOffline extends XmppState {
  const XmppOffline();
}

class XmppConnecting extends XmppState {
  const XmppConnecting(
    this.account, {
    this.reconnecting = false,
    this.lastError,
  });
  final String account;
  final bool reconnecting;

  /// Why the last attempt failed and when the next one follows, if known.
  final String? lastError;
}

class XmppOnline extends XmppState {
  const XmppOnline({
    required this.account,
    required this.boundJid,
    this.unstable,
  });
  final String account;
  final String boundJid;

  /// Set while the connection is unstable (late server acks or replies, or
  /// repeated drops): why. Null when stable.
  final String? unstable;
}

class XmppFailed extends XmppState {
  const XmppFailed(this.message);
  final String message;
}

/// The server rejected the password or device token, on the first sign-in
/// or on a later reconnect (device unlinked, token revoked, password
/// changed). The session has stopped; the app must sign in again with new
/// credentials instead of retrying.
class XmppAuthFailed extends XmppFailed {
  const XmppAuthFailed(super.message, {required this.account});
  final String account;
}

/// Another copy of the app (or another session with the same device id)
/// signed in with this account and took over our resource; the server closed
/// this session (`<conflict/>`). The session has stopped instead of taking
/// the resource back, so the two copies do not keep replacing each other.
/// Connect again only when the user asks.
class XmppReplaced extends XmppFailed {
  const XmppReplaced(super.message, {required this.account});
  final String account;
}

/// One line in the connection log shown in Settings.
class XmppLogEntry {
  const XmppLogEntry(this.time, this.text);
  final DateTime time;
  final String text;
}

/// Where to connect. Defaults to the dev server from [DevConfig]; null when
/// none is configured.
typedef XmppServer = ({
  String host,
  int port,
  String domain,
  bool plaintext,
  bool directTls,
  List<String> pins,
});

final xmppServerProvider = Provider<XmppServer?>((ref) {
  final host = DevConfig.xmppHost;
  if (host == null) return null;
  final plaintext = DevConfig.xmppAllowPlaintext;
  return (
    host: host,
    port: DevConfig.xmppPort,
    domain: DevConfig.xmppDomain,
    plaintext: plaintext,
    // TLS settings only matter without plaintext.
    directTls: !plaintext && DevConfig.xmppDirectTls,
    pins: plaintext ? const <String>[] : DevConfig.xmppTlsPins,
  );
});

final xmppClientFactoryProvider = Provider<XmppClientFactory>(
  (ref) => RustXmppClient.new,
);

/// OS network changes (interface up/down, Wi-Fi switch). connectivity_plus
/// covers macOS, Windows and Linux (NetworkManager); each change makes the
/// session reconnect at once instead of waiting for timeouts.
///
/// One subscription lives for the whole app and is never cancelled: on macOS
/// cancelling the last listener stops connectivity_plus's shared path
/// monitor, after which `checkConnectivity()` reports no network and
/// livekit_client refuses to join calls ("no internet connection").
final networkChangesProvider = Provider<Stream<Object?>>(
  (ref) => _networkChanges,
);

final Stream<Object?> _networkChanges = () {
  try {
    final changes = Connectivity().onConnectivityChanged
        .handleError((Object _) {})
        .asBroadcastStream();
    changes.listen((_) {}); // keeps the native monitor running
    return changes;
  } catch (_) {
    // No connectivity service (e.g. Linux without NetworkManager).
    return const Stream<Object?>.empty();
  }
}();

final xmppControllerProvider = NotifierProvider<XmppController, XmppState>(
  XmppController.new,
);

final xmppLogProvider = NotifierProvider<XmppLog, List<XmppLogEntry>>(
  XmppLog.new,
);

class XmppLog extends Notifier<List<XmppLogEntry>> {
  static const maxEntries = 200;

  @override
  List<XmppLogEntry> build() => const [];

  void add(String text) {
    final next = [...state, XmppLogEntry(DateTime.now(), text)];
    state = next.length > maxEntries
        ? next.sublist(next.length - maxEntries)
        : next;
  }
}

/// What the chat layer needs from the XMPP connection.
abstract interface class XmppChatTransport {
  /// Every event from the current session (broadcast).
  Stream<XmppEvent> get events;

  /// Returns the message id.
  String sendChatMessage({required String to, required String body});

  void sendChatState({required String to, required String state});

  void sendDisplayed({required String to, required String id});

  /// Plain-text message features (the developer sign-in); each returns the
  /// stanza id. See [XmppClient.sendCorrection] and the others.
  String sendCorrection({
    required String to,
    required String replaces,
    required String body,
  });

  String sendRetraction({required String to, required String target});

  String sendReply({
    required String to,
    required String body,
    required String replyTo,
    String? replyToJid,
  });

  String sendReaction({
    required String to,
    required String target,
    required List<String> emojis,
  });
}

/// What the call layer needs from the XMPP connection.
abstract interface class XmppCallTransport {
  /// Every event from the current session (broadcast), replayed from the
  /// start of the session to a new listener.
  Stream<XmppEvent> get events;

  /// Sends a call signal; throws when not connected.
  void sendCallSignal({required String to, required String payload});
}

/// Custom payloads (the Skylar encrypted envelope uses this).
abstract interface class XmppPayloadTransport {
  /// Every event from the current session; payloads arrive as
  /// [XmppEventKind.payload] with `namespace` and `text` (the XML).
  Stream<XmppEvent> get events;

  /// Sends one namespaced XML element; returns the message id. See
  /// [XmppClient.sendPayload] for [fallbackBody] and [encryptionName].
  String sendPayload({
    required String to,
    required String xml,
    StoreHint storeHint = StoreHint.none,
    bool outbox = true,
    String? fallbackBody,
    String? encryptionName,
  });

  /// Delivers payloads in [ns] as events, in this and every later session.
  void registerPayloadNamespace(String ns);
}

/// Group chats: rooms, members, invitations and bookmarks. Messages to a
/// joined room go through [XmppChatTransport] / [XmppPayloadTransport]
/// addressed to the room's bare JID.
abstract interface class XmppGroupTransport {
  Stream<XmppEvent> get events;

  /// The server's group chat service, or null.
  Future<String?> mucService();

  Future<JoinedRoom> joinRoom(String room, String nick);

  Future<void> leaveRoom(String room);

  List<JoinedRoom> joinedRooms();

  List<Occupant> roomOccupants(String room);

  Future<JoinedRoom> createRoom(String room, String nick, RoomConfig config);

  Future<void> setRoomConfig(String room, RoomConfig config);

  Future<void> destroyRoom(String room, {String? reason});

  Future<List<RoomMember>> roomMembers(String room);

  Future<void> setRoomAffiliation(
    String room,
    String jid,
    String affiliation, {
    String? reason,
  });

  Future<String> setRoomSubject(String room, String subject);

  Future<String> sendDirectInvite(String to, String room, {String? reason});

  Future<void> declineRoomInvite(String room, String inviter, {String? reason});

  Future<List<Bookmark>> bookmarks();

  Future<void> setBookmark(Bookmark bookmark);

  Future<void> removeBookmark(String room);

  /// Our roster contacts' bare JIDs (invitations from them are accepted
  /// on their own).
  List<RosterItem> roster();

  /// A namespaced payload to a room (as groupchat), e.g. the plain leave
  /// announcement of the developer sign-in. Same as
  /// [XmppPayloadTransport.sendPayload].
  String sendPayload({
    required String to,
    required String xml,
    StoreHint storeHint = StoreHint.none,
    bool outbox = true,
    String? fallbackBody,
    String? encryptionName,
  });

  /// Same as [XmppPayloadTransport.registerPayloadNamespace].
  void registerPayloadNamespace(String ns);
}

class XmppController extends Notifier<XmppState>
    implements
        XmppChatTransport,
        XmppCallTransport,
        XmppPayloadTransport,
        XmppGroupTransport {
  XmppClient? _client;
  StreamSubscription<XmppEvent>? _sub;
  StreamSubscription<Object?>? _network;
  Completer<String>? _pendingSignIn;
  final _events = StreamController<XmppEvent>.broadcast();

  /// Payload namespaces the app registered; every session starts with them.
  final Set<String> _payloadNamespaces = {};

  /// Events of the current session, replayed to late subscribers. The chat
  /// repository starts listening only once the chat screen opens, after
  /// ejabberd has already sent offline messages and contact presence.
  final List<XmppEvent> _sessionEvents = [];
  static const _maxSessionEvents = 2000;

  // --- Catch-up from the archive (XEP-0313) after a fresh session --------

  /// Archive id of the newest message seen (live or caught up): where the
  /// next catch-up starts. Persisted per account ([ArchiveCursorStore]).
  String? _archiveCursor;
  Future<void> _archiveCursorLoad = Future.value();

  /// When the previous fresh session of this sign-in came online (local
  /// clock), for a catch-up by time when no archive id is known yet.
  DateTime? _sessionStart;

  /// Archive id of the newest message seen per room (key
  /// `<account>#room:<room>` in [ArchiveCursorStore]).
  final Map<String, String> _roomCursors = {};

  /// Messages fetched from a room's archive when we know nothing of it yet
  /// (a new device, or the first join).
  static const roomHistoryPageSize = 50;

  /// Bumped for every catch-up and on teardown; a run that finds it
  /// changed stops.
  int _catchUpRun = 0;
  bool _catchingUp = false;

  /// The newest live archive id that arrived while a catch-up ran.
  String? _liveDuringCatchUp;

  /// Messages per archive request, and how many requests one catch-up
  /// makes at most.
  static const catchUpPageSize = 100;
  static const catchUpMaxPages = 50;

  /// How far before the previous session's start a catch-up by time
  /// reaches back (clock differences with the server). Overlaps are
  /// dropped by the message ids.
  static const catchUpMargin = Duration(minutes: 2);

  @override
  XmppState build() {
    ref.onDispose(() {
      _teardown();
      _events.close();
    });
    return const XmppOffline();
  }

  /// The current session's events so far, then live ones.
  @override
  Stream<XmppEvent> get events {
    late final StreamController<XmppEvent> controller;
    StreamSubscription<XmppEvent>? live;
    controller = StreamController<XmppEvent>(
      onListen: () {
        for (final e in List.of(_sessionEvents)) {
          controller.add(e);
        }
        live = _events.stream.listen(controller.add, onDone: controller.close);
      },
      onCancel: () => live?.cancel(),
    );
    return controller.stream;
  }

  XmppClient _connected() {
    final client = _client;
    if (client == null) throw StateError('Not connected');
    return client;
  }

  @override
  String sendChatMessage({required String to, required String body}) =>
      _connected().sendMessage(to: to, body: body);

  @override
  void sendCallSignal({required String to, required String payload}) {
    _connected().sendCallSignal(to: to, payload: payload);
  }

  @override
  void sendChatState({required String to, required String state}) =>
      _connected().sendChatState(to: to, state: state);

  @override
  void sendDisplayed({required String to, required String id}) =>
      _connected().sendDisplayed(to: to, id: id);

  @override
  String sendPayload({
    required String to,
    required String xml,
    StoreHint storeHint = StoreHint.none,
    bool outbox = true,
    String? fallbackBody,
    String? encryptionName,
  }) => _connected().sendPayload(
    to: to,
    xml: xml,
    storeHint: storeHint,
    outbox: outbox,
    fallbackBody: fallbackBody,
    encryptionName: encryptionName,
  );

  @override
  void registerPayloadNamespace(String ns) {
    if (_payloadNamespaces.add(ns)) _client?.registerPayloadNamespace(ns);
  }

  // --- Contacts, presence, profiles, blocking, archive, discovery ---------
  // Pass-throughs to the current session; each throws a [StateError] when
  // not connected. Events (roster pushes, subscription requests, avatar
  // changes, blocklist pushes) arrive on [events].

  @override
  List<RosterItem> roster() => _client?.roster() ?? const [];

  Future<void> setRosterItem(
    String jid, {
    String? name,
    List<String> groups = const [],
  }) => _connected().setRosterItem(jid, name: name, groups: groups);

  Future<void> removeRosterItem(String jid) =>
      _connected().removeRosterItem(jid);

  void subscribe(String jid) => _connected().subscribe(jid);

  void unsubscribe(String jid) => _connected().unsubscribe(jid);

  void approveSubscription(String jid) => _connected().approveSubscription(jid);

  void denySubscription(String jid) => _connected().denySubscription(jid);

  void setPresence(PresenceShow show, {String? status, int priority = 0}) =>
      _connected().setPresence(show, status: status, priority: priority);

  /// XEP-0352 client state. Remembered and applied to every later session.
  void setClientActive(bool active) {
    _clientActive = active;
    _client?.setClientActive(active);
  }

  bool _clientActive = true;

  Future<LastActivity> lastActivity(String jid) =>
      _connected().lastActivity(jid);

  Future<VCard> getVcard([String? jid]) => _connected().getVcard(jid);

  Future<void> setVcard(VCard card) => _connected().setVcard(card);

  Future<List<String>> blocklist() => _connected().blocklist();

  Future<void> block(List<String> jids) => _connected().block(jids);

  Future<void> unblock(List<String> jids) => _connected().unblock(jids);

  Future<MamPage> mamQuery(MamQuery query) => _connected().mamQuery(query);

  Future<MamPage> catchUp({String? afterId, int limit = 0}) =>
      _connected().catchUp(afterId: afterId, limit: limit);

  @override
  String sendCorrection({
    required String to,
    required String replaces,
    required String body,
  }) => _connected().sendCorrection(to: to, replaces: replaces, body: body);

  @override
  String sendRetraction({required String to, required String target}) =>
      _connected().sendRetraction(to: to, target: target);

  @override
  String sendReply({
    required String to,
    required String body,
    required String replyTo,
    String? replyToJid,
  }) => _connected().sendReply(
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
  }) => _connected().sendReaction(to: to, target: target, emojis: emojis);

  Future<DiscoInfo> discoInfo({String? jid, String? node}) =>
      _connected().discoInfo(jid: jid, node: node);

  Future<List<DiscoItem>> discoItems({String? jid, String? node}) =>
      _connected().discoItems(jid: jid, node: node);

  Future<UploadService?> uploadService() => _connected().uploadService();

  // --- Group chats ----------------------------------------------------------

  @override
  Future<String?> mucService() => _connected().mucService();

  @override
  Future<JoinedRoom> joinRoom(String room, String nick) =>
      _connected().joinRoom(room, nick);

  @override
  Future<void> leaveRoom(String room) => _connected().leaveRoom(room);

  @override
  List<JoinedRoom> joinedRooms() => _client?.joinedRooms() ?? const [];

  @override
  List<Occupant> roomOccupants(String room) =>
      _client?.roomOccupants(room) ?? const [];

  @override
  Future<JoinedRoom> createRoom(String room, String nick, RoomConfig config) =>
      _connected().createRoom(room, nick, config);

  @override
  Future<void> setRoomConfig(String room, RoomConfig config) =>
      _connected().setRoomConfig(room, config);

  @override
  Future<void> destroyRoom(String room, {String? reason}) =>
      _connected().destroyRoom(room, reason: reason);

  @override
  Future<List<RoomMember>> roomMembers(String room) =>
      _connected().roomMembers(room);

  @override
  Future<void> setRoomAffiliation(
    String room,
    String jid,
    String affiliation, {
    String? reason,
  }) => _connected().setRoomAffiliation(room, jid, affiliation, reason: reason);

  @override
  Future<String> setRoomSubject(String room, String subject) =>
      _connected().setRoomSubject(room, subject);

  @override
  Future<String> sendDirectInvite(String to, String room, {String? reason}) =>
      _connected().sendDirectInvite(to, room, reason: reason);

  @override
  Future<void> declineRoomInvite(
    String room,
    String inviter, {
    String? reason,
  }) => _connected().declineRoomInvite(room, inviter, reason: reason);

  @override
  Future<List<Bookmark>> bookmarks() => _connected().bookmarks();

  @override
  Future<void> setBookmark(Bookmark bookmark) =>
      _connected().setBookmark(bookmark);

  @override
  Future<void> removeBookmark(String room) => _connected().removeBookmark(room);

  Future<UploadSlot> requestUploadSlot({
    required String filename,
    required int size,
    String? contentType,
  }) => _connected().requestUploadSlot(
    filename: filename,
    size: size,
    contentType: contentType,
  );

  XmppLog get _log => ref.read(xmppLogProvider.notifier);

  /// Signs in to the dev server from [DevConfig]. Completes with the bound
  /// JID, or throws a [StateError] with a readable reason (also when the
  /// server rejects the password or token; the state is then
  /// [XmppAuthFailed]).
  ///
  /// With [token] (the per-device "device pass" from phone sign-in) the
  /// session logs in with SASL X-OAUTH2 and [password] is ignored. With
  /// [resource] (the device id) it binds exactly that resource; otherwise
  /// the server picks one. Messages left unsent by the previous run of this
  /// account are restored and sent after sign-in.
  Future<String> signIn({
    required String username,
    String password = '',
    String? token,
    String? resource,
  }) async {
    final server = ref.read(xmppServerProvider);
    if (server == null) {
      throw StateError(
        'No dev server configured. Run with '
        '--dart-define-from-file=config/dev.json',
      );
    }
    _teardown();

    final account = username.contains('@')
        ? username
        : '$username@${server.domain}';
    final client = _client = ref.read(xmppClientFactoryProvider)(
      XmppConfig(
        jid: account,
        password: password,
        token: token,
        resource: resource,
        host: server.host,
        port: server.port,
        allowPlaintext: server.plaintext,
        connectTimeoutSecs: 10,
        directTls: server.directTls,
        tlsPins: server.pins,
        iqTimeoutSecs: 0,
        payloadNamespaces: _payloadNamespaces.toList(),
      ),
    );
    state = XmppConnecting(account);
    _log.add(
      'Connecting to ${server.host}:${server.port} as $account'
      '${resource != null ? '/$resource' : ''}'
      '${token != null ? ' with a device token' : ''}'
      '${server.plaintext
          ? ''
          : server.directTls
          ? ' (direct TLS)'
          : ' (STARTTLS)'}'
      '${server.pins.isNotEmpty ? ', pinned key' : ''}',
    );

    final first = _pendingSignIn = Completer<String>();
    final store = ref.read(outboxStoreProvider);
    _archiveCursor = null;
    _roomCursors.clear();
    _sessionStart = null;
    // Read while the session connects; the first catch-up waits for it.
    final cursorLoad = _archiveCursorLoad = ref
        .read(archiveCursorStoreProvider)
        .load(account)
        .then((id) {
          if (identical(_client, client)) _archiveCursor ??= id;
        }, onError: (Object _) {});
    unawaited(cursorLoad);
    final saved = await store.load(account);
    if (!identical(_client, client)) return first.future; // superseded
    if (saved.isNotEmpty) {
      client.restoreOutbox(saved);
      _log.add('Restored ${saved.length} unsent message(s)');
    }
    if (!_clientActive) client.setClientActive(false);

    _sub = client.events().listen(
      (event) => _onEvent(account, event, first),
      onError: (Object e) {
        _log.add('Error: $e');
        if (!first.isCompleted) first.completeError(StateError('$e'));
        _teardown();
        state = XmppFailed('$e');
      },
      onDone: () {
        // The session ended without signOut (closed by the native side).
        if (!first.isCompleted) {
          first.completeError(StateError('Connection closed'));
        }
        if (identical(_client, client)) {
          _log.add('Connection closed');
          _teardown();
          state = const XmppFailed('Connection closed');
        }
      },
    );
    _network = ref
        .read(networkChangesProvider)
        .listen((_) => _onNetworkChange(client));
    return first.future;
  }

  void signOut() {
    if (_client != null) _log.add('Signed out');
    _teardown();
    state = const XmppOffline();
  }

  Future<int> ping() async {
    final client = _client;
    if (client == null || state is! XmppOnline) {
      throw StateError('Not connected');
    }
    final ms = await client.ping();
    _log.add('Ping: $ms ms');
    return ms;
  }

  /// Reconnect at once (skip the backoff wait, or replace a dead link).
  /// Called on OS network changes; also usable from a "retry" button.
  void reconnectNow() {
    final client = _client;
    if (client == null) return;
    _log.add('Reconnect now');
    _tryReconnect(client);
  }

  void _onNetworkChange(XmppClient client) {
    if (!identical(_client, client)) return;
    _log.add('Network changed');
    _tryReconnect(client);
  }

  /// The native session may already be closed (for example after a refused
  /// password, before its `closed` event arrives here): nothing to reconnect.
  void _tryReconnect(XmppClient client) {
    try {
      client.reconnectNow();
    } catch (e) {
      _log.add('Reconnect skipped: $e');
    }
  }

  /// Plain-text message, for testing the connection only.
  void sendTestMessage({required String to, required String body}) {
    _connected().sendMessage(to: to, body: body);
    _log.add('→ $to: $body');
  }

  /// Hands [e] to every listener and keeps it for late ones.
  void _publish(XmppEvent e) {
    _sessionEvents.add(e);
    if (_sessionEvents.length > _maxSessionEvents) {
      _sessionEvents.removeRange(0, _sessionEvents.length - _maxSessionEvents);
    }
    if (!_events.isClosed) _events.add(e);
  }

  void _onEvent(String account, XmppEvent e, Completer<String> first) {
    _publish(e);
    final archiveId = e.stanzaId;
    // A group message carries its room's archive id, not ours.
    if (e.groupchat) {
      final room = e.room;
      if (room != null && archiveId != null) {
        _setRoomCursor(account, room, archiveId);
      }
    } else if (archiveId != null) {
      if (_catchingUp) _liveDuringCatchUp = archiveId;
      _setArchiveCursor(account, archiveId);
    }
    switch (e.kind) {
      case XmppEventKind.connecting:
        final current = state;
        if (current is XmppOnline) {
          _log.add('Connection lost, reconnecting…');
          state = XmppConnecting(account, reconnecting: true);
        } else if (current is XmppConnecting && e.text != null) {
          _log.add(e.text!);
          state = XmppConnecting(
            account,
            reconnecting: current.reconnecting,
            lastError: e.text,
          );
        }
      case XmppEventKind.online:
        final jid = e.jid ?? account;
        _log.add(e.resumed ? 'Resumed session $jid' : 'Online as $jid');
        state = XmppOnline(account: account, boundJid: jid);
        if (!first.isCompleted) first.complete(jid);
        // A resumed stream lost nothing; a fresh one may have.
        if (!e.resumed) _startCatchUp(account);
      case XmppEventKind.connectFailed:
        final message = e.text ?? 'Sign-in failed';
        _log.add(message);
        if (!first.isCompleted) first.completeError(StateError(message));
        state = XmppFailed(message);
        _teardown();
      case XmppEventKind.authFailed:
        final message = e.text ?? 'The server rejected the sign-in';
        _log.add('Sign-in rejected: $message');
        if (!first.isCompleted) first.completeError(StateError(message));
        state = XmppAuthFailed(message, account: account);
        _teardown();
      case XmppEventKind.replaced:
        final message =
            e.text ?? 'Another session signed in with the same device';
        _log.add('Replaced by another session: $message');
        if (!first.isCompleted) first.completeError(StateError(message));
        state = XmppReplaced(message, account: account);
        _teardown();
      case XmppEventKind.unstable:
        final current = state;
        final reason = e.text ?? 'Connection unstable';
        _log.add(reason);
        if (current is XmppOnline) {
          state = XmppOnline(
            account: current.account,
            boundJid: current.boundJid,
            unstable: reason,
          );
        }
      case XmppEventKind.stable:
        final current = state;
        _log.add('Connection stable again');
        if (current is XmppOnline) {
          state = XmppOnline(
            account: current.account,
            boundJid: current.boundJid,
          );
        }
      case XmppEventKind.outboxChanged:
        final client = _client;
        if (client != null) {
          unawaited(
            ref.read(outboxStoreProvider).save(account, client.outbox()),
          );
        }
      case XmppEventKind.message:
        _log.add('← ${e.jid}: ${e.text}');
      case XmppEventKind.presence:
        _log.add('${e.jid} is ${e.available ? 'online' : 'offline'}');
      case XmppEventKind.sendFailed:
        _log.add('Message ${e.id} failed${e.jid != null ? ' (${e.jid})' : ''}');
      case XmppEventKind.callSignal:
        _log.add('Call signal from ${e.jid}');
      case XmppEventKind.payload:
        _log.add('Payload ${e.namespace} from ${e.jid}');
      case XmppEventKind.rosterLoaded:
        _log.add('Roster: ${_client?.roster().length ?? 0} contact(s)');
      case XmppEventKind.subscriptionRequest:
        _log.add('${e.jid} asks to see our presence');
      case XmppEventKind.subscribed:
        _log.add('${e.jid} accepted our subscription');
      case XmppEventKind.unsubscribed:
        _log.add('${e.jid} refused or cancelled our subscription');
      case XmppEventKind.blocked:
        _log.add('Blocked ${e.items.join(', ')}');
      case XmppEventKind.unblocked:
        _log.add(
          e.items.isEmpty
              ? 'Unblocked everyone'
              : 'Unblocked ${e.items.join(', ')}',
        );
      case XmppEventKind.roomJoined:
        _log.add('Joined ${e.room} as ${e.nick}');
        // A join (or the rejoin after a fresh session) may have missed
        // messages: fetch them from the room's archive.
        if (e.room case final room?) _startRoomCatchUp(account, room);
      case XmppEventKind.roomJoinFailed:
        _log.add('Could not join ${e.room}: ${e.text}');
      case XmppEventKind.roomLeft:
        _log.add('Left ${e.room} (${e.text})');
      case XmppEventKind.roomInvite:
        _log.add('${e.jid} invites us to ${e.room}');
      case XmppEventKind.rosterItem:
      case XmppEventKind.unsubscribe:
      case XmppEventKind.occupant:
      case XmppEventKind.roomSubject:
      case XmppEventKind.roomInviteDeclined:
      case XmppEventKind.roomConfigChanged:
      case XmppEventKind.roomAffiliation:
      case XmppEventKind.bookmark:
      case XmppEventKind.bookmarkRemoved:
      case XmppEventKind.avatarChanged:
      case XmppEventKind.correction:
      case XmppEventKind.retraction:
      case XmppEventKind.reaction:
      case XmppEventKind.acked:
      case XmppEventKind.delivered:
      case XmppEventKind.displayed:
      case XmppEventKind.chatState:
      case XmppEventKind.closed:
        break;
    }
  }

  static String _roomKey(String account, String room) => '$account#room:$room';

  void _setRoomCursor(String account, String room, String archiveId) {
    if (_roomCursors[room] == archiveId) return;
    _roomCursors[room] = archiveId;
    unawaited(
      ref
          .read(archiveCursorStoreProvider)
          .save(_roomKey(account, room), archiveId),
    );
  }

  /// After joining [room]: fetches what its archive holds since the last
  /// message seen there, or its newest [roomHistoryPageSize] messages when
  /// nothing is known yet, and hands them to the listeners like live
  /// events. Listeners drop repeats by message id.
  void _startRoomCatchUp(String account, String room) {
    final client = _client;
    if (client == null) return;
    final run = _catchUpRun;
    unawaited(() async {
      bool stale() => run != _catchUpRun || !identical(_client, client);
      try {
        final after =
            _roomCursors[room] ??
            await ref
                .read(archiveCursorStoreProvider)
                .load(_roomKey(account, room));
        if (stale()) return;
        var count = 0;
        String? cursor = after;
        void deliver(MamPage page) {
          for (final e in page.messages) {
            if (e.kind == XmppEventKind.callSignal) continue;
            _publish(e);
            count++;
          }
          cursor = page.last ?? cursor;
        }

        if (after == null) {
          final page = await client.roomMamQuery(
            room,
            const MamQuery(before: '', max: roomHistoryPageSize),
          );
          if (stale()) return;
          deliver(page);
        } else {
          for (var i = 0; i < catchUpMaxPages; i++) {
            final page = await client.roomCatchUp(
              room,
              afterId: cursor,
              limit: catchUpPageSize,
            );
            if (stale()) return;
            deliver(page);
            if (page.complete || page.messages.isEmpty) break;
          }
        }
        if (cursor case final end?) _setRoomCursor(account, room, end);
        if (count > 0) _log.add('Fetched $count message(s) of $room');
      } catch (e) {
        if (!stale()) _log.add('History of $room failed: $e');
      }
    }());
  }

  void _setArchiveCursor(String account, String archiveId) {
    if (_archiveCursor == archiveId) return;
    _archiveCursor = archiveId;
    unawaited(ref.read(archiveCursorStoreProvider).save(account, archiveId));
  }

  /// After a fresh session (not a resumed one): fetches from the archive
  /// what arrived since the last archive id seen, and hands it to the
  /// listeners like live events (with `stanzaId` and `timestampMs` set).
  /// They drop what they already have by message id (origin id), so the
  /// overlap with offline messages delivered at the same time is harmless.
  ///
  /// Without an archive id, the first session of a sign-in fetches nothing
  /// (what was read before is unknown); later ones fetch by time from the
  /// previous session's start.
  void _startCatchUp(String account) {
    final client = _client;
    if (client == null) return;
    final previousStart = _sessionStart;
    _sessionStart = DateTime.now();
    final run = ++_catchUpRun;
    _catchingUp = true;
    _liveDuringCatchUp = null;
    unawaited(
      _archiveCursorLoad.then((_) async {
        if (run != _catchUpRun || !identical(_client, client)) return;
        final after = _archiveCursor;
        if (after == null && previousStart == null) {
          _catchingUp = false;
          return;
        }
        return _catchUp(
          account,
          client,
          run,
          after: after,
          since: after == null ? previousStart!.subtract(catchUpMargin) : null,
        );
      }),
    );
  }

  Future<void> _catchUp(
    String account,
    XmppClient client,
    int run, {
    String? after,
    DateTime? since,
  }) async {
    bool stale() => run != _catchUpRun || !identical(_client, client);
    final archived = <String>{};
    var count = 0;
    var cursor = after;
    void deliver(MamPage page) {
      for (final e in page.messages) {
        if (e.stanzaId case final id?) archived.add(id);
        // A call signal from the archive is long over: never ring for it.
        if (e.kind == XmppEventKind.callSignal) continue;
        _publish(e);
        count++;
      }
      cursor = page.last ?? cursor;
    }

    try {
      var done = false;
      if (cursor == null && since != null) {
        final page = await client.mamQuery(
          MamQuery(
            startMs: BigInt.from(since.toUtc().millisecondsSinceEpoch),
            max: catchUpPageSize,
          ),
        );
        if (stale()) return;
        deliver(page);
        done = page.complete || page.messages.isEmpty || cursor == null;
      }
      for (var i = 0; !done && i < catchUpMaxPages; i++) {
        final page = await client.catchUp(
          afterId: cursor,
          limit: catchUpPageSize,
        );
        if (stale()) return;
        deliver(page);
        done = page.complete || page.messages.isEmpty;
      }
      if (count > 0) _log.add('Caught up $count message(s) from the archive');
    } catch (e) {
      if (!stale()) _log.add('Catch-up from the archive failed: $e');
    } finally {
      if (run == _catchUpRun) {
        _catchingUp = false;
        // A live message newer than the archive pages wins; otherwise the
        // last page's end is the newest point seen.
        final live = _liveDuringCatchUp;
        final end = cursor;
        if (!stale() &&
            end != null &&
            (live == null || archived.contains(live))) {
          _setArchiveCursor(account, end);
        }
      }
    }
  }

  void _teardown() {
    _catchUpRun++;
    _catchingUp = false;
    _sub?.cancel();
    _sub = null;
    _network?.cancel();
    _network = null;
    _client?.close();
    _client = null;
    _sessionEvents.clear();
    final pending = _pendingSignIn;
    _pendingSignIn = null;
    if (pending != null && !pending.isCompleted) {
      pending.completeError(StateError('Sign-in cancelled'));
    }
  }
}
