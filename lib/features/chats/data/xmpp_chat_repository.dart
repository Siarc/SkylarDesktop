import 'dart:async';

import '../../xmpp/xmpp_client.dart';
import '../../xmpp/xmpp_controller.dart';
import '../domain/models.dart';
import 'chat_repository.dart';

/// Direct chats over the live XMPP connection, in plain text.
///
/// Dev stage: no message history (MAM), no encryption, no group chats yet.
/// Chats are the known dev contacts plus anyone who writes to us; the chat id
/// is the contact's bare JID. Ticks are real: server ack (XEP-0198),
/// delivery receipt (XEP-0184) and read marker (XEP-0333).
class XmppChatRepository implements ChatRepository {
  XmppChatRepository({
    required this.transport,
    required this.selfJid,
    Iterable<String> contacts = const [],
    DateTime Function()? clock,
    this.typingTimeout = const Duration(seconds: 30),
  }) : _now = clock ?? DateTime.now {
    for (final jid in contacts) {
      final bare = _bare(jid);
      if (bare != selfJid) _ensureChat(bare);
    }
    _sub = transport.events.listen(_onEvent);
  }

  final XmppChatTransport transport;

  /// Our bare JID, e.g. `alice@localhost`.
  final String selfJid;
  final Duration typingTimeout;
  final DateTime Function() _now;

  final Map<String, Chat> _chats = {};
  final Map<String, List<Message>> _messages = {};
  final Map<String, Timer> _typingTimers = {};
  final Map<String, String> _lastDisplayedSent = {};
  final Set<String> _typingSent = {};
  final _changes = StreamController<void>.broadcast();
  late final StreamSubscription<XmppEvent> _sub;
  bool _disposed = false;

  static String _bare(String jid) => jid.split('/').first;

  static String displayName(String jid) {
    final local = jid.split('@').first;
    return local.isEmpty ? jid : local[0].toUpperCase() + local.substring(1);
  }

  // --- ChatRepository -------------------------------------------------------

  @override
  Stream<List<Chat>> watchChats() => _watch(_sortedChats);

  @override
  Stream<List<Message>> watchMessages(String chatId) =>
      _watch(() => List.unmodifiable(_messages[chatId] ?? const <Message>[]));

  @override
  Future<void> sendText(String chatId, String text) async {
    final body = text.trim();
    if (body.isEmpty) return;
    _ensureChat(chatId);
    // The message itself carries <active/>, which ends our typing state.
    _typingSent.remove(chatId);
    String id;
    var status = MessageStatus.sending;
    try {
      id = transport.sendChatMessage(to: chatId, body: body);
    } catch (_) {
      id = 'failed-${_now().microsecondsSinceEpoch}';
      status = MessageStatus.failed;
    }
    _append(
      Message(
        id: id,
        chatId: chatId,
        senderJid: selfJid,
        text: body,
        sentAt: _now(),
        outgoing: true,
        status: status,
      ),
    );
  }

  @override
  String openDirectChat(String jid) {
    final bare = _bare(jid.trim());
    if (!_chats.containsKey(bare)) {
      _ensureChat(bare);
      _notify();
    }
    return bare;
  }

  @override
  Future<void> markRead(String chatId) async {
    final chat = _chats[chatId];
    if (chat == null) return;
    if (chat.unreadCount > 0) {
      _chats[chatId] = chat.copyWith(unreadCount: 0);
      _notify();
    }
    final lastIncoming = _messages[chatId]?.lastWhere(
      (m) => !m.outgoing,
      orElse: () => _none,
    );
    if (lastIncoming == null || identical(lastIncoming, _none)) return;
    if (_lastDisplayedSent[chatId] == lastIncoming.id) return;
    _lastDisplayedSent[chatId] = lastIncoming.id;
    try {
      transport.sendDisplayed(to: chatId, id: lastIncoming.id);
    } catch (_) {}
  }

  @override
  void setTyping(String chatId, bool typing) {
    final changed = typing
        ? _typingSent.add(chatId)
        : _typingSent.remove(chatId);
    if (!changed) return;
    try {
      transport.sendChatState(
        to: chatId,
        state: typing ? 'composing' : 'paused',
      );
    } catch (_) {}
  }

  @override
  void dispose() {
    _disposed = true;
    _sub.cancel();
    for (final t in _typingTimers.values) {
      t.cancel();
    }
    _changes.close();
  }

  // --- events ---------------------------------------------------------------

  void _onEvent(XmppEvent e) {
    final from = e.jid == null ? null : _bare(e.jid!);
    switch (e.kind) {
      case XmppEventKind.message:
        if (from == null || from == selfJid) return;
        // A sender re-sends unacked messages after a fresh session, with the
        // same id, so the same message can arrive twice.
        final id = e.id;
        if (id != null &&
            (_messages[from]?.any((m) => !m.outgoing && m.id == id) ?? false)) {
          return;
        }
        _ensureChat(from);
        _setTyping(from, false);
        _append(
          Message(
            id: e.id ?? 'in-${_now().microsecondsSinceEpoch}',
            chatId: from,
            senderJid: from,
            text: e.text ?? '',
            sentAt: _now(),
            outgoing: false,
          ),
        );
      case XmppEventKind.acked:
        _advance(e.id, MessageStatus.sent);
      case XmppEventKind.delivered:
        // Only the recipient's own client can confirm delivery.
        _advance(e.id, MessageStatus.delivered, from: from);
      case XmppEventKind.sendFailed:
        _fail(e.id);
      case XmppEventKind.displayed:
        if (from != null && e.id != null) _markReadUpTo(from, e.id!);
      case XmppEventKind.chatState:
        if (from == null || !_chats.containsKey(from)) return;
        _setTyping(from, e.text == 'composing');
      case XmppEventKind.presence:
        if (from == null || from == selfJid) return;
        final chat = _chats[from];
        if (chat == null) return;
        _chats[from] = chat.withPeer(
          Contact(
            jid: from,
            name: chat.peer?.name ?? displayName(from),
            online: e.available,
            lastSeen: e.available ? null : _now(),
          ),
        );
        _notify();
      case XmppEventKind.callSignal: // handled by the call layer
      case XmppEventKind.payload: // handled by the feature that registered it
      case XmppEventKind.outboxChanged: // persisted by XmppController
      case XmppEventKind.authFailed:
      case XmppEventKind.unstable:
      case XmppEventKind.stable:
      case XmppEventKind.connecting:
      case XmppEventKind.online:
      case XmppEventKind.connectFailed:
      case XmppEventKind.closed:
      // Not shown in chats yet (phase 3c/3e UI).
      case XmppEventKind.rosterLoaded:
      case XmppEventKind.rosterItem:
      case XmppEventKind.subscriptionRequest:
      case XmppEventKind.subscribed:
      case XmppEventKind.unsubscribed:
      case XmppEventKind.unsubscribe:
      case XmppEventKind.avatarChanged:
      case XmppEventKind.blocked:
      case XmppEventKind.unblocked:
      case XmppEventKind.correction:
      case XmppEventKind.retraction:
      case XmppEventKind.reaction:
        break;
    }
  }

  /// Moves an outgoing message forward, never backwards (a receipt can
  /// arrive before the server ack).
  void _advance(String? id, MessageStatus status, {String? from}) {
    if (id == null) return;
    for (final entry in _messages.entries) {
      if (from != null && entry.key != from) continue;
      final list = entry.value;
      final i = list.indexWhere((m) => m.id == id && m.outgoing);
      if (i < 0) continue;
      if (list[i].status.index < status.index &&
          list[i].status != MessageStatus.failed) {
        _replace(entry.key, i, list[i].copyWith(status: status));
      }
      return;
    }
  }

  void _fail(String? id) {
    if (id == null) return;
    for (final entry in _messages.entries) {
      final list = entry.value;
      final i = list.indexWhere((m) => m.id == id && m.outgoing);
      if (i < 0) continue;
      if (list[i].status != MessageStatus.read) {
        _replace(entry.key, i, list[i].copyWith(status: MessageStatus.failed));
      }
      return;
    }
  }

  void _markReadUpTo(String chatId, String id) {
    final list = _messages[chatId];
    if (list == null) return;
    final upTo = list.indexWhere((m) => m.id == id);
    if (upTo < 0) return;
    for (var i = 0; i <= upTo; i++) {
      final m = list[i];
      // A failed message never reached the peer, whatever they read later.
      if (m.outgoing &&
          m.status != MessageStatus.read &&
          m.status != MessageStatus.failed) {
        _replace(
          chatId,
          i,
          m.copyWith(status: MessageStatus.read),
          notify: false,
        );
      }
    }
    _notify();
  }

  void _setTyping(String chatId, bool typing) {
    final chat = _chats[chatId];
    if (chat == null) return;
    _typingTimers.remove(chatId)?.cancel();
    if (typing) {
      _typingTimers[chatId] = Timer(
        typingTimeout,
        () => _setTyping(chatId, false),
      );
    }
    if (chat.typing != typing) {
      _chats[chatId] = chat.copyWith(typing: typing);
      _notify();
    }
  }

  // --- state ----------------------------------------------------------------

  static final Message _none = Message(
    id: '',
    chatId: '',
    senderJid: '',
    text: '',
    sentAt: DateTime.fromMillisecondsSinceEpoch(0),
    outgoing: false,
  );

  void _ensureChat(String jid) {
    _chats.putIfAbsent(
      jid,
      () => Chat(
        id: jid,
        kind: ChatKind.direct,
        title: displayName(jid),
        peer: Contact(jid: jid, name: displayName(jid)),
      ),
    );
  }

  void _append(Message m) {
    (_messages[m.chatId] ??= []).add(m);
    final chat = _chats[m.chatId]!;
    _chats[m.chatId] = chat.copyWith(
      lastMessage: m,
      unreadCount: m.outgoing ? chat.unreadCount : chat.unreadCount + 1,
    );
    _notify();
  }

  void _replace(
    String chatId,
    int index,
    Message updated, {
    bool notify = true,
  }) {
    _messages[chatId]![index] = updated;
    final chat = _chats[chatId]!;
    if (chat.lastMessage?.id == updated.id) {
      _chats[chatId] = chat.copyWith(lastMessage: updated);
    }
    if (notify) _notify();
  }

  List<Chat> _sortedChats() {
    final list = _chats.values.toList()
      ..sort((a, b) {
        final at = a.lastActivity, bt = b.lastActivity;
        if (at == null && bt == null) return a.title.compareTo(b.title);
        if (at == null) return 1;
        if (bt == null) return -1;
        return bt.compareTo(at);
      });
    return List.unmodifiable(list);
  }

  Stream<T> _watch<T>(T Function() snapshot) {
    late final StreamController<T> controller;
    StreamSubscription<void>? sub;
    controller = StreamController<T>(
      onListen: () {
        controller.add(snapshot());
        sub = _changes.stream.listen(
          (_) => controller.add(snapshot()),
          onDone: controller.close,
        );
      },
      onCancel: () => sub?.cancel(),
    );
    return controller.stream;
  }

  void _notify() {
    if (!_disposed) _changes.add(null);
  }
}
