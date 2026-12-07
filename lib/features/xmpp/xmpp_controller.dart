import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/config/dev_config.dart';
import 'xmpp_client.dart';

sealed class XmppState {
  const XmppState();
}

class XmppOffline extends XmppState {
  const XmppOffline();
}

class XmppConnecting extends XmppState {
  const XmppConnecting(this.account, {this.reconnecting = false});
  final String account;
  final bool reconnecting;
}

class XmppOnline extends XmppState {
  const XmppOnline({required this.account, required this.boundJid});
  final String account;
  final String boundJid;
}

class XmppFailed extends XmppState {
  const XmppFailed(this.message);
  final String message;
}

/// One line in the connection log shown in Settings.
class XmppLogEntry {
  const XmppLogEntry(this.time, this.text);
  final DateTime time;
  final String text;
}

/// Where to connect. Defaults to the dev server from [DevConfig]; null when
/// none is configured.
typedef XmppServer = ({String host, int port, String domain, bool plaintext});

final xmppServerProvider = Provider<XmppServer?>((ref) {
  final host = DevConfig.xmppHost;
  if (host == null) return null;
  return (
    host: host,
    port: DevConfig.xmppPort,
    domain: DevConfig.xmppDomain,
    plaintext: DevConfig.xmppAllowPlaintext,
  );
});

final xmppClientFactoryProvider = Provider<XmppClientFactory>(
  (ref) => RustXmppClient.new,
);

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
}

/// What the call layer needs from the XMPP connection.
abstract interface class XmppCallTransport {
  /// Every event from the current session (broadcast), replayed from the
  /// start of the session to a new listener.
  Stream<XmppEvent> get events;

  /// Sends a call signal; throws when not connected.
  void sendCallSignal({required String to, required String payload});
}

class XmppController extends Notifier<XmppState>
    implements XmppChatTransport, XmppCallTransport {
  XmppClient? _client;
  StreamSubscription<XmppEvent>? _sub;
  Completer<String>? _pendingSignIn;
  final _events = StreamController<XmppEvent>.broadcast();

  /// Events of the current session, replayed to late subscribers. The chat
  /// repository starts listening only once the chat screen opens, after
  /// ejabberd has already sent offline messages and contact presence.
  final List<XmppEvent> _sessionEvents = [];
  static const _maxSessionEvents = 2000;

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

  XmppLog get _log => ref.read(xmppLogProvider.notifier);

  /// Signs in to the dev server from [DevConfig]. Completes with the bound
  /// JID, or throws a [StateError] with a readable reason.
  ///
  /// With [token] (the per-device "device pass" from phone sign-in) the
  /// session logs in with SASL X-OAUTH2 and [password] is ignored. With
  /// [resource] (the device id) it binds exactly that resource; otherwise
  /// the server picks one.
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
      ),
    );
    state = XmppConnecting(account);
    _log.add(
      'Connecting to ${server.host}:${server.port} as $account'
      '${resource != null ? '/$resource' : ''}'
      '${token != null ? ' with a device token' : ''}',
    );

    final first = _pendingSignIn = Completer<String>();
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

  /// Plain-text message, for testing the connection only.
  void sendTestMessage({required String to, required String body}) {
    _connected().sendMessage(to: to, body: body);
    _log.add('→ $to: $body');
  }

  void _onEvent(String account, XmppEvent e, Completer<String> first) {
    _sessionEvents.add(e);
    if (_sessionEvents.length > _maxSessionEvents) {
      _sessionEvents.removeRange(0, _sessionEvents.length - _maxSessionEvents);
    }
    if (!_events.isClosed) _events.add(e);
    switch (e.kind) {
      case XmppEventKind.connecting:
        if (state is XmppOnline) {
          _log.add('Connection lost, reconnecting…');
          state = XmppConnecting(account, reconnecting: true);
        }
      case XmppEventKind.online:
        final jid = e.jid ?? account;
        _log.add(e.resumed ? 'Resumed session $jid' : 'Online as $jid');
        state = XmppOnline(account: account, boundJid: jid);
        if (!first.isCompleted) first.complete(jid);
      case XmppEventKind.connectFailed:
        final message = e.text ?? 'Sign-in failed';
        _log.add(message);
        if (!first.isCompleted) first.completeError(StateError(message));
        state = XmppFailed(message);
        _teardown();
      case XmppEventKind.message:
        _log.add('← ${e.jid}: ${e.text}');
      case XmppEventKind.presence:
        _log.add('${e.jid} is ${e.available ? 'online' : 'offline'}');
      case XmppEventKind.sendFailed:
        _log.add('Message ${e.id} failed${e.jid != null ? ' (${e.jid})' : ''}');
      case XmppEventKind.callSignal:
        _log.add('Call signal from ${e.jid}');
      case XmppEventKind.acked:
      case XmppEventKind.delivered:
      case XmppEventKind.displayed:
      case XmppEventKind.chatState:
      case XmppEventKind.closed:
        break;
    }
  }

  void _teardown() {
    _sub?.cancel();
    _sub = null;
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
