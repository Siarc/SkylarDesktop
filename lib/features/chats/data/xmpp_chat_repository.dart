import 'dart:async';
import 'dart:io';
import 'dart:math';

import '../../attachments/application/attachment_service.dart';
import '../../attachments/data/image_preview.dart';
import '../../attachments/domain/attachment.dart';

import '../../e2ee/application/e2ee_messenger.dart';
import '../../e2ee/application/e2ee_service.dart';
import '../../e2ee/domain/e2ee_content.dart';
import '../../xmpp/xmpp_client.dart';
import '../../xmpp/xmpp_controller.dart';
import '../domain/models.dart';
import 'chat_repository.dart';

part 'xmpp_chat_attachments.dart';
part 'xmpp_chat_groups.dart';
part 'xmpp_chat_message_actions.dart';

/// Direct and group chats over the live XMPP connection.
///
/// Two modes:
/// - **End-to-end encrypted** (phone sign-in, [e2ee] set): every message,
///   delivery receipt, read marker and typing state travels inside the
///   Skylar envelope (docs/E2EE_ENVELOPE.md). Nothing is ever sent in plain
///   text: if encryption fails the message shows as failed with the reason.
///   Plain-text stanzas that arrive are ignored.
/// - **Plain text** (the developer password sign-in, debug builds only):
///   XMPP bodies with XEP-0184 receipts, XEP-0333 markers and XEP-0085
///   typing. Its chats are labelled unencrypted.
///
/// Multi-device: what our other devices send arrives as carbons (or, for
/// envelopes, as our own copies) and shows as our outgoing message in the
/// chat with the recipient; their receipts, read markers and typing never
/// count as the contact's. After a fresh session [XmppController] replays
/// what the archive holds since the last message seen (catch-up); repeats
/// are dropped by message id.
///
/// Group chats (XEP-0045 rooms, see xmpp_chat_groups.dart) use the room's
/// bare JID as chat id; they have no delivery or read ticks.
///
/// Dev stage: no older history (scrolling back through MAM). Chats are the
/// known dev contacts plus anyone who writes to us; a direct chat's id is
/// the contact's bare JID. Ticks are real: server ack (XEP-0198), delivery
/// and read.
class XmppChatRepository implements ChatRepository {
  XmppChatRepository({
    required this.transport,
    required this.selfJid,
    this.e2ee,
    this.groups,
    this.attachments,
    this.imagePreview,
    Iterable<String> contacts = const [],
    DateTime Function()? clock,
    this.typingTimeout = const Duration(seconds: 30),
    this.leaveGrace = const Duration(seconds: 5),
    void Function(String line)? log,
    bool Function(String jid)? isBlocked,
    bool Function(String jid)? isContact,
  }) : _now = clock ?? DateTime.now,
       _log = log ?? ((_) {}),
       _isBlocked = isBlocked ?? ((_) => false),
       _isContact = isContact ?? ((_) => false) {
    for (final jid in contacts) {
      final bare = _bare(jid);
      if (bare != selfJid) _ensureChat(bare);
    }
    _sub = transport.events.listen(_onEvent);
    _secureSub = e2ee?.incoming.listen(_onSecure);
    // Plain leave announcements (developer sign-in; encrypted groups send
    // them inside the envelope).
    if (groups != null && e2ee == null) {
      groups!.registerPayloadNamespace(groupNamespace);
    }
    // Signed in before this repository existed: bring back the groups.
    if (groups != null) unawaited(_restoreGroups());
  }

  final XmppChatTransport transport;

  /// Our bare JID, e.g. `alice@localhost`.
  final String selfJid;

  /// The encrypted envelope; null for the plain-text developer sign-in.
  final E2eeMessenger? e2ee;

  /// Group chats; null leaves them out.
  final XmppGroupTransport? groups;

  /// Encrypted files (encrypted mode only).
  final AttachmentService? attachments;

  /// Size and preview of an image to send; null sends images without one.
  final Future<ImagePreview?> Function(String path)? imagePreview;
  final Duration typingTimeout;

  /// How long a leave announcement from someone still in the room waits
  /// for them to go (see xmpp_chat_groups.dart, leaving).
  final Duration leaveGrace;

  /// Namespace of Skylar's plain group payloads (developer sign-in), e.g.
  /// the leave announcement `<left xmlns="urn:skylar:group:0"/>`.
  static const groupNamespace = 'urn:skylar:group:0';
  final DateTime Function() _now;
  final void Function(String line) _log;

  /// Messages from contacts we blocked are dropped (the server should
  /// already refuse them; XEP-0191).
  final bool Function(String jid) _isBlocked;

  /// Group invitations from roster contacts are accepted on their own.
  final bool Function(String jid) _isContact;

  /// Shown instead of a message that could not be decrypted.
  static const undecryptableText = "Couldn't decrypt this message";

  bool get encrypted => e2ee != null;

  final Map<String, Chat> _chats = {};
  final Map<String, List<Message>> _messages = {};
  final Map<String, Timer> _typingTimers = {};
  final Map<String, String> _lastDisplayedSent = {};
  final Set<String> _typingSent = {};

  /// Running uploads and downloads, by message id.
  final Map<String, TransferAbort> _transfers = {};

  /// Encrypted mode: stanza id → message id (server acks and bounces
  /// refer to the stanza).
  final Map<String, String> _stanzaToMessage = {};

  /// Encrypted mode: peer devices whose safety number changed, per chat.
  final Map<String, Set<DeviceAddress>> _changedIdentities = {};

  /// Messages deleted on this device only; copies that arrive again stay
  /// hidden.
  final Set<String> _deletedForMe = {};

  /// When each (message, sender) reaction set was last applied.
  final Map<String, DateTime> _reactionAt = {};

  /// Group chats by room JID, and invitations waiting for an answer.
  final Map<String, _Group> _groups = {};
  final Map<String, GroupInvite> _invites = {};

  final _changes = StreamController<void>.broadcast();
  late final StreamSubscription<XmppEvent> _sub;
  StreamSubscription<E2eeIncoming>? _secureSub;
  final _random = Random.secure();
  bool _disposed = false;

  static String _bare(String jid) => jid.split('/').first;

  static String displayName(String jid) {
    final local = jid.split('@').first;
    return local.isEmpty ? jid : local[0].toUpperCase() + local.substring(1);
  }

  String _newId() => List.generate(
    16,
    (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();

  // --- ChatRepository -------------------------------------------------------

  @override
  Stream<List<Chat>> watchChats() => _watch(_sortedChats);

  @override
  Stream<List<Message>> watchMessages(String chatId) =>
      _watch(() => List.unmodifiable(_messages[chatId] ?? const <Message>[]));

  @override
  Future<void> sendText(String chatId, String text, {String? replyTo}) async {
    final body = text.trim();
    if (body.isEmpty) return;
    _ensureChat(chatId);
    // The message itself ends our typing state.
    _typingSent.remove(chatId);
    if (encrypted) return _sendEncrypted(chatId, body, replyTo: replyTo);

    String id;
    var status = MessageStatus.sending;
    final blocked = _cannotSend(chatId);
    try {
      if (blocked != null) throw StateError(blocked);
      if (replyTo == null) {
        id = transport.sendChatMessage(to: chatId, body: body);
      } else {
        final original = _indexOf(chatId, replyTo);
        id = transport.sendReply(
          to: chatId,
          body: body,
          replyTo: replyTo,
          replyToJid: original < 0
              ? null
              : _messages[chatId]![original].senderJid,
        );
      }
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
        replyTo: replyTo,
        error: status == MessageStatus.failed ? blocked : null,
      ),
    );
  }

  Future<void> _sendEncrypted(
    String chatId,
    String body, {
    String? replyTo,
  }) async {
    final sentAt = _now();
    final message = Message(
      id: _newId(),
      chatId: chatId,
      senderJid: selfJid,
      text: body,
      sentAt: sentAt,
      outgoing: true,
      status: MessageStatus.sending,
      replyTo: replyTo,
    );
    _append(message);
    if (_chats[chatId]?.safetyNumberChanged ?? false) {
      return _failMessage(
        chatId,
        message.id,
        'The safety number changed. Accept it to keep sending.',
      );
    }
    final blocked = _cannotSend(chatId);
    if (blocked != null) return _failMessage(chatId, message.id, blocked);
    try {
      final sent = await _seal(
        chatId,
        TextContent(
          id: message.id,
          sentAt: sentAt.toUtc(),
          body: body,
          replyTo: replyTo,
        ),
        E2eeDelivery.message,
      );
      _stanzaToMessage[sent.stanzaId] = message.id;
      _noteChangedIdentities(chatId, sent.message.safetyNumberChanged);
    } on E2eeException catch (e) {
      _log('E2EE: message to $chatId not sent: ${e.failure.name}');
      if (e.failure == E2eeFailure.safetyNumberChanged && e.device != null) {
        _noteChangedIdentities(chatId, [e.device!]);
      }
      _failMessage(chatId, message.id, _reason(e));
    } catch (e) {
      _log('E2EE: message to $chatId not sent: $e');
      _failMessage(chatId, message.id, 'Not sent: $e');
    }
  }

  /// Encrypts [content] for chat [chatId] and sends it: to the peer in a
  /// direct chat, as one groupchat message to every member's devices in a
  /// group.
  Future<E2eeSent> _seal(String chatId, E2eeContent content, E2eeDelivery how) {
    final messenger = e2ee!;
    final group = _groups[chatId];
    if (group == null) return messenger.send(chatId, content, delivery: how);
    return messenger.sendToRoom(
      chatId,
      _recipientsOf(group),
      content,
      delivery: how,
    );
  }

  static String _reason(E2eeException e) => switch (e.failure) {
    E2eeFailure.noRecipients when e.message.contains('group') =>
      'Not sent: no member of the group has a device that can receive '
          'encrypted messages.',
    E2eeFailure.noRecipients =>
      'Not sent: the recipient has no device that can receive encrypted '
          'messages.',
    E2eeFailure.safetyNumberChanged =>
      'Not sent: the safety number changed. Accept it to keep sending.',
    E2eeFailure.notReady => 'Not sent: this device has no encryption keys.',
    E2eeFailure.badContent => 'Not sent: the message is too large.',
    _ => 'Not sent: encryption failed (${e.failure.name}).',
  };

  /// Sends [content] to [chatId] inside the envelope, ignoring failures
  /// (receipts, markers, typing: best effort, logged).
  void _sendControl(String chatId, E2eeContent content, E2eeDelivery how) {
    if (e2ee == null) return;
    if (_chats[chatId]?.safetyNumberChanged ?? false) return;
    if (_groups.containsKey(chatId)) {
      // No per-member delivery receipts or read markers in groups.
      if (content is ReceiptContent || content is DisplayedContent) return;
      if (_cannotSend(chatId) != null) return;
    }
    unawaited(
      _seal(chatId, content, how).then<void>(
        (_) {},
        onError: (Object e) =>
            _log('E2EE: ${content.type} to $chatId not sent: $e'),
      ),
    );
  }

  @override
  Future<void> sendFile(String chatId, String path) => _sendFile(chatId, path);

  @override
  Future<void> downloadAttachment(String chatId, String messageId) =>
      _download(chatId, messageId);

  @override
  Future<void> retryAttachment(String chatId, String messageId) =>
      _retryAttachment(chatId, messageId);

  @override
  void cancelAttachment(String chatId, String messageId) =>
      _transfers[messageId]?.abort();

  @override
  Future<void> editMessage(String chatId, String messageId, String text) =>
      _edit(chatId, messageId, text);

  @override
  Future<void> deleteForEveryone(String chatId, String messageId) =>
      _deleteForEveryone(chatId, messageId);

  @override
  void deleteForMe(String chatId, String messageId) =>
      _deleteForMe(chatId, messageId);

  @override
  Future<void> toggleReaction(String chatId, String messageId, String emoji) =>
      _toggleReaction(chatId, messageId, emoji);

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
      (m) => !m.outgoing && !m.undecryptable,
      orElse: () => _none,
    );
    if (lastIncoming == null || identical(lastIncoming, _none)) return;
    // No read markers in groups.
    if (_groups.containsKey(chatId)) return;
    if (_lastDisplayedSent[chatId] == lastIncoming.id) return;
    _lastDisplayedSent[chatId] = lastIncoming.id;
    if (encrypted) {
      return _sendControl(
        chatId,
        DisplayedContent(
          id: _newId(),
          sentAt: _now().toUtc(),
          upTo: lastIncoming.id,
        ),
        E2eeDelivery.control,
      );
    }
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
    if (_cannotSend(chatId) != null) return;
    if (encrypted) {
      return _sendControl(
        chatId,
        TypingContent(
          id: _newId(),
          sentAt: _now().toUtc(),
          state: typing ? TypingState.composing : TypingState.paused,
        ),
        E2eeDelivery.ephemeral,
      );
    }
    try {
      transport.sendChatState(
        to: chatId,
        state: typing ? 'composing' : 'paused',
      );
    } catch (_) {}
  }

  @override
  Stream<GroupDetails?> watchGroup(String chatId) =>
      _watch(() => _details(chatId));

  @override
  Stream<List<GroupInvite>> watchGroupInvites() =>
      _watch(() => List.unmodifiable(_invites.values));

  @override
  Future<String> createGroup(String name, List<String> members) =>
      _createGroup(name, members);

  @override
  Future<void> addGroupMembers(String chatId, List<String> jids) =>
      _addMembers(chatId, jids);

  @override
  Future<void> removeGroupMember(String chatId, String jid) =>
      _removeMember(chatId, jid);

  @override
  Future<void> leaveGroup(String chatId) => _leave(chatId);

  @override
  Future<void> renameGroup(String chatId, String name) => _rename(chatId, name);

  @override
  Future<void> acceptGroupInvite(String room) => _acceptInvite(room);

  @override
  Future<void> declineGroupInvite(String room) => _declineInvite(room);

  @override
  Future<void> acceptSafetyNumberChange(String chatId) async {
    final devices = _changedIdentities.remove(chatId);
    final messenger = e2ee;
    if (devices != null && messenger != null) {
      for (final device in devices) {
        await messenger.service.trustNewIdentity(device);
      }
      _log('E2EE: accepted the new safety number of $chatId');
    }
    final chat = _chats[chatId];
    if (chat != null && chat.safetyNumberChanged) {
      _chats[chatId] = chat.copyWith(safetyNumberChanged: false);
      _notify();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    for (final t in _transfers.values) {
      t.abort();
    }
    _sub.cancel();
    _secureSub?.cancel();
    for (final t in _typingTimers.values) {
      t.cancel();
    }
    _changes.close();
  }

  // --- XMPP events ----------------------------------------------------------

  void _onEvent(XmppEvent e) {
    final from = e.jid == null ? null : _bare(e.jid!);
    // Sent by our own account: a carbon of what another of our devices
    // sent, or our own message from the archive. Its chat is the recipient.
    final ours = e.outgoing || from == selfJid;
    if (e.groupchat && e.kind != XmppEventKind.payload) {
      return _onGroupMessage(e);
    }
    switch (e.kind) {
      case XmppEventKind.message:
        if (from == null) return;
        if (encrypted) {
          // Never show unauthenticated plain text in an encrypted account.
          if (!ours) _log('Ignored an unencrypted message from $from');
          return;
        }
        if (ours) return _onOwnPlainMessage(e);
        if (_isBlocked(from)) return;
        // A sender re-sends unacked messages after a fresh session, with the
        // same id, and catch-up from the archive repeats what arrived live:
        // the same message can arrive twice.
        final id = e.id ?? e.originId;
        if (id != null &&
            (_messages[from]?.any((m) => !m.outgoing && m.id == id) ?? false)) {
          return;
        }
        _ensureChat(from);
        _setTyping(from, false);
        _append(
          Message(
            id: id ?? 'in-${_now().microsecondsSinceEpoch}',
            chatId: from,
            senderJid: from,
            text: e.text ?? '',
            sentAt: _sentAt(e),
            outgoing: false,
            replyTo: e.refId,
          ),
        );
      case XmppEventKind.correction:
      case XmppEventKind.retraction:
      case XmppEventKind.reaction:
        _onPlainAction(e);
      case XmppEventKind.acked:
        _advance(_messageId(e.id), MessageStatus.sent);
      case XmppEventKind.delivered:
        // Only the recipient's own client can confirm delivery; our other
        // device's receipt to the contact says nothing about ours.
        if (!encrypted && !ours) {
          _advance(e.id, MessageStatus.delivered, from: from);
        }
      case XmppEventKind.sendFailed:
        _fail(_messageId(e.id));
      case XmppEventKind.displayed:
        if (encrypted || from == null || e.id == null) return;
        if (ours) {
          // Our other device read the contact's messages.
          final to = e.to;
          if (to != null) _clearUnread(_bare(to));
          return;
        }
        _markReadUpTo(from, e.id!);
      case XmppEventKind.chatState:
        // Our own typing on another device is not the contact's.
        if (encrypted || ours || from == null || !_chats.containsKey(from)) {
          return;
        }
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
      case XmppEventKind.online:
        // A resumed session is still in its rooms.
        if (!e.resumed) unawaited(_restoreGroups());
      case XmppEventKind.roomJoined:
      case XmppEventKind.roomJoinFailed:
      case XmppEventKind.roomLeft:
      case XmppEventKind.occupant:
      case XmppEventKind.roomSubject:
      case XmppEventKind.roomInvite:
      case XmppEventKind.roomInviteDeclined:
      case XmppEventKind.roomConfigChanged:
      case XmppEventKind.roomAffiliation:
      case XmppEventKind.bookmark:
      case XmppEventKind.bookmarkRemoved:
        if (groups != null) _onRoomEvent(e);
      case XmppEventKind.payload:
        // Envelopes arrive through [e2ee]; plain group payloads are ours.
        if (e.groupchat &&
            e.namespace == groupNamespace &&
            groups != null &&
            !encrypted) {
          _onGroupPayload(e);
        }
      case XmppEventKind.callSignal: // handled by the call layer
      case XmppEventKind.outboxChanged: // persisted by XmppController
      case XmppEventKind.authFailed:
      case XmppEventKind.replaced:
      case XmppEventKind.unstable:
      case XmppEventKind.stable:
      case XmppEventKind.connecting:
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
        break;
    }
  }

  /// Plain text: a message our account sent from another device (a sent
  /// carbon) or from this one (the archive): shown as ours in the chat with
  /// the recipient, once.
  void _onOwnPlainMessage(XmppEvent e) {
    final to = e.to == null ? null : _bare(e.to!);
    if (to == null || to == selfJid) return;
    final id = e.id ?? e.originId;
    if (id != null &&
        (_messages[to]?.any((m) => m.outgoing && m.id == id) ?? false)) {
      return;
    }
    _ensureChat(to);
    _append(
      Message(
        id: id ?? 'out-${_now().microsecondsSinceEpoch}',
        chatId: to,
        senderJid: selfJid,
        text: e.text ?? '',
        sentAt: _sentAt(e),
        outgoing: true,
      ),
    );
  }

  /// When a message was sent: its delay stamp (offline storage, archive,
  /// carbons), else now.
  DateTime _sentAt(XmppEvent e) {
    final ms = e.timestampMs;
    return ms == null
        ? _now()
        : DateTime.fromMillisecondsSinceEpoch(ms.toInt());
  }

  void _clearUnread(String chatId) {
    final chat = _chats[chatId];
    if (chat != null && chat.unreadCount > 0) {
      _chats[chatId] = chat.copyWith(unreadCount: 0);
      _notify();
    }
  }

  /// The message a stanza id belongs to (they differ in encrypted mode).
  String? _messageId(String? stanzaId) =>
      stanzaId == null ? null : _stanzaToMessage[stanzaId] ?? stanzaId;

  // --- encrypted envelopes --------------------------------------------------

  void _onSecure(E2eeIncoming incoming) {
    switch (incoming) {
      case E2eeReceived(:final message):
        _onDecrypted(message);
      case E2eeUndecryptable(:final failure, :final device):
        final from = incoming.fromUser;
        // Our own other device's copy: we can't tell which chat it was.
        if (from == selfJid) return;
        final chatId = incoming.room ?? from;
        if (incoming.room != null && !_groups.containsKey(chatId)) return;
        _ensureChat(chatId);
        if (failure == E2eeFailure.safetyNumberChanged && device != null) {
          _noteChangedIdentities(chatId, [device]);
        }
        final id = 'undecryptable-${incoming.stanzaId ?? _newId()}';
        if (_messages[chatId]?.any((m) => m.id == id) ?? false) return;
        _append(
          Message(
            id: id,
            chatId: chatId,
            senderJid: from,
            text: undecryptableText,
            sentAt: _now(),
            outgoing: false,
            undecryptable: true,
          ),
        );
    }
  }

  void _onDecrypted(DecryptedMessage m) {
    final chatId = m.chatJid;
    final content = m.content;
    // A group we don't know (left, or never joined): nothing to show it in.
    if (m.group && !_groups.containsKey(chatId)) return;
    final senderName = m.group && !m.outgoing
        ? _groups[chatId]?.nickOf(m.sender.user)
        : null;
    switch (content) {
      case TextContent(:final id, :final body, :final replyTo):
        if (!m.outgoing && _isBlocked(m.sender.user)) return;
        // Same envelope seen again (MAM overlap, a re-sent copy).
        if (_messages[chatId]?.any((x) => x.id == id) ?? false) return;
        _ensureChat(chatId);
        if (!m.outgoing) _setTyping(chatId, false);
        _append(
          Message(
            id: id,
            chatId: chatId,
            senderJid: m.sender.user,
            senderName: senderName,
            text: body,
            sentAt: content.sentAt.toLocal(),
            outgoing: m.outgoing,
            replyTo: replyTo,
          ),
        );
        if (!m.outgoing) {
          _sendControl(
            chatId,
            ReceiptContent(id: _newId(), sentAt: _now().toUtc(), of: [id]),
            E2eeDelivery.control,
          );
        }
      case ReceiptContent(:final of):
        // Our other device confirming its own receipt says nothing here.
        if (m.outgoing || m.group) return;
        for (final id in of) {
          _advance(id, MessageStatus.delivered, from: chatId);
        }
      case DisplayedContent(:final upTo):
        if (m.outgoing) return _clearUnread(chatId); // read on another device
        if (!m.group) _markReadUpTo(chatId, upTo);
      case TypingContent(:final state):
        if (m.outgoing || !_chats.containsKey(chatId)) return;
        _setTyping(chatId, state == TypingState.composing);
      case CorrectionContent(:final replaces, :final body):
        _applyCorrection(
          chatId,
          replaces,
          body,
          mine: m.outgoing,
          sender: m.sender.user,
        );
      case RetractionContent(:final retracts):
        _applyRetraction(
          chatId,
          retracts,
          mine: m.outgoing,
          sender: m.sender.user,
        );
      case ReactionContent(:final to, :final reactions):
        if (!m.outgoing && _isBlocked(m.sender.user)) return;
        _applyReaction(
          chatId,
          to,
          reactions,
          mine: m.outgoing,
          sender: m.sender.user,
          at: content.sentAt,
        );
      case FileContent():
        _onFile(m, content);
      case CallSignalContent():
        break; // the call layer reads these
      case GroupLeaveContent(:final id, :final sentAt):
        // Our own other device left: the bookmark's removal handles it.
        if (!m.group || m.outgoing) return;
        _onMemberLeft(chatId, m.sender.user, id: id, sentAt: sentAt.toLocal());
      case UnknownContent(:final type):
        _log('E2EE: ignored content of unknown type "$type"');
    }
  }

  void _noteChangedIdentities(String chatId, Iterable<DeviceAddress> devices) {
    final peers = devices.where((d) => d.user == chatId).toList();
    if (peers.isEmpty) return;
    (_changedIdentities[chatId] ??= {}).addAll(peers);
    _ensureChat(chatId);
    final chat = _chats[chatId]!;
    if (!chat.safetyNumberChanged) {
      _chats[chatId] = chat.copyWith(safetyNumberChanged: true);
      _notify();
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

  void _failMessage(String chatId, String id, String reason) {
    final list = _messages[chatId];
    final i = list?.indexWhere((m) => m.id == id) ?? -1;
    if (i < 0) return;
    _replace(
      chatId,
      i,
      list![i].copyWith(status: MessageStatus.failed, error: reason),
    );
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
    if (_groups.containsKey(jid)) return _ensureGroupChat(jid);
    _chats.putIfAbsent(
      jid,
      () => Chat(
        id: jid,
        kind: ChatKind.direct,
        title: displayName(jid),
        peer: Contact(jid: jid, name: displayName(jid)),
        encrypted: encrypted,
      ),
    );
  }

  void _append(Message m) {
    if (_deletedForMe.contains(m.id)) return;
    (_messages[m.chatId] ??= []).add(m);
    final chat = _chats[m.chatId]!;
    _chats[m.chatId] = chat.copyWith(
      lastMessage: m,
      unreadCount: m.outgoing || m.groupEvent != null
          ? chat.unreadCount
          : chat.unreadCount + 1,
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
