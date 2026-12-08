part of 'xmpp_chat_repository.dart';

/// Edits, deletions and reactions in [XmppChatRepository] (phase 3e).
///
/// Encrypted mode: [CorrectionContent], [RetractionContent] and
/// [ReactionContent] inside the envelope (docs/E2EE_ENVELOPE.md, section 5).
/// Plain-text mode (developer sign-in): XEP-0308 corrections, XEP-0424
/// retractions and XEP-0444 reactions; replies are XEP-0461 in both modes'
/// sense (encrypted: `replyTo` in [TextContent]).
///
/// Only a message's own sender may edit or delete it; edits and deletions
/// of unknown messages or of someone else's are ignored. Each sender has
/// one set of reactions per message, and a newer set replaces the older.
extension _MessageActions on XmppChatRepository {
  /// Most reactions one sender may put on one message; longer lists are cut.
  static const maxReactions = 20;

  /// An emoji (with modifiers and joiners) is a few code units; anything
  /// longer is not a reaction.
  static const maxReactionLength = 32;

  /// The message [id] in [chatId] when it was written by [sender] ([mine]:
  /// by us, from this or another of our devices), or -1.
  int _indexBySender(
    String chatId,
    String id, {
    required bool mine,
    required String sender,
  }) =>
      _messages[chatId]?.indexWhere(
        (m) => m.id == id && m.outgoing == mine && m.senderJid == sender,
      ) ??
      -1;

  // --- outgoing -------------------------------------------------------------

  Future<void> _edit(String chatId, String messageId, String text) async {
    final body = text.trim();
    final i = _indexBySender(chatId, messageId, mine: true, sender: selfJid);
    if (body.isEmpty || i < 0) return;
    final m = _messages[chatId]![i];
    if (!m.isText || m.status == MessageStatus.failed || m.text == body) {
      return;
    }
    _replace(chatId, i, m.copyWith(text: body, edited: true));
    if (encrypted) {
      return _sendControl(
        chatId,
        CorrectionContent(
          id: _newId(),
          sentAt: _now().toUtc(),
          replaces: messageId,
          body: body,
        ),
        E2eeDelivery.message,
      );
    }
    try {
      transport.sendCorrection(to: chatId, replaces: messageId, body: body);
    } catch (e) {
      _log('Correction to $chatId not sent: $e');
    }
  }

  Future<void> _deleteForEveryone(String chatId, String messageId) async {
    final i = _indexBySender(chatId, messageId, mine: true, sender: selfJid);
    if (i < 0) return;
    final m = _messages[chatId]![i];
    if (m.deleted) return;
    _transfers[messageId]?.abort();
    // Never reached the peer: nothing to retract.
    if (m.status == MessageStatus.failed) {
      return _deleteForMe(chatId, messageId);
    }
    _replace(chatId, i, m.asDeleted());
    if (encrypted) {
      return _sendControl(
        chatId,
        RetractionContent(
          id: _newId(),
          sentAt: _now().toUtc(),
          retracts: messageId,
        ),
        E2eeDelivery.message,
      );
    }
    try {
      transport.sendRetraction(to: chatId, target: messageId);
    } catch (e) {
      _log('Retraction to $chatId not sent: $e');
    }
  }

  void _deleteForMe(String chatId, String messageId) {
    final list = _messages[chatId];
    final i = _indexOf(chatId, messageId);
    if (list == null || i < 0) return;
    _transfers[messageId]?.abort();
    // A copy arriving again (archive, re-sent) stays hidden.
    _deletedForMe.add(messageId);
    list.removeAt(i);
    final chat = _chats[chatId]!;
    if (chat.lastMessage?.id == messageId) {
      _chats[chatId] = chat.withLastMessage(list.isEmpty ? null : list.last);
    }
    _notify();
  }

  Future<void> _toggleReaction(
    String chatId,
    String messageId,
    String emoji,
  ) async {
    final i = _indexOf(chatId, messageId);
    if (i < 0) return;
    final m = _messages[chatId]![i];
    if (m.deleted || m.undecryptable) return;
    final mine = m.myReactions.contains(emoji)
        ? [
            for (final e in m.myReactions)
              if (e != emoji) e,
          ]
        : [...m.myReactions, emoji];
    _reactionAt['$messageId\u0000$selfJid'] = _now();
    _replace(chatId, i, m.copyWith(myReactions: mine));
    if (encrypted) {
      return _sendControl(
        chatId,
        ReactionContent(
          id: _newId(),
          sentAt: _now().toUtc(),
          to: messageId,
          reactions: mine,
        ),
        E2eeDelivery.message,
      );
    }
    try {
      transport.sendReaction(to: chatId, target: messageId, emojis: mine);
    } catch (e) {
      _log('Reaction to $chatId not sent: $e');
    }
  }

  // --- incoming -------------------------------------------------------------

  /// [sender] corrected their message [targetId] to [body].
  void _applyCorrection(
    String chatId,
    String targetId,
    String body, {
    required bool mine,
    required String sender,
  }) {
    final i = _indexBySender(chatId, targetId, mine: mine, sender: sender);
    if (i < 0) {
      _log('Ignored an edit of unknown message $targetId in $chatId');
      return;
    }
    final m = _messages[chatId]![i];
    if (!m.isText || body.trim().isEmpty) return;
    _replace(chatId, i, m.copyWith(text: body, edited: true));
  }

  /// [sender] deleted their message [targetId] for everyone.
  void _applyRetraction(
    String chatId,
    String targetId, {
    required bool mine,
    required String sender,
  }) {
    final i = _indexBySender(chatId, targetId, mine: mine, sender: sender);
    if (i < 0) {
      _log('Ignored a deletion of unknown message $targetId in $chatId');
      return;
    }
    final m = _messages[chatId]![i];
    if (m.deleted) return;
    _transfers[targetId]?.abort();
    _replace(chatId, i, m.asDeleted());
  }

  /// [sender]'s whole set of reactions to [targetId] is now [emojis]. A set
  /// older than one already applied ([at], when known) is ignored.
  void _applyReaction(
    String chatId,
    String targetId,
    List<String> emojis, {
    required bool mine,
    required String sender,
    DateTime? at,
  }) {
    final i = _indexOf(chatId, targetId);
    if (i < 0) return;
    final m = _messages[chatId]![i];
    if (m.deleted) return;
    final key = '$targetId\u0000${mine ? selfJid : sender}';
    final stamp = at ?? _now();
    final previous = _reactionAt[key];
    if (previous != null && stamp.isBefore(previous)) return;
    _reactionAt[key] = stamp;
    final set = <String>[
      for (final e in emojis.toSet())
        if (e.isNotEmpty && e.length <= maxReactionLength) e,
    ].take(maxReactions).toList();
    if (mine) {
      _replace(chatId, i, m.copyWith(myReactions: set));
      return;
    }
    final reactions = Map.of(m.reactions);
    if (set.isEmpty) {
      reactions.remove(sender);
    } else {
      reactions[sender] = set;
    }
    _replace(chatId, i, m.copyWith(reactions: reactions));
  }

  /// A plain-text correction, retraction or reaction event (developer
  /// sign-in). Ours from another device (`outgoing`) belong to the chat
  /// with `to`.
  void _onPlainAction(XmppEvent e) {
    if (encrypted) return;
    final target = e.refId;
    final from = e.jid == null ? null : XmppChatRepository._bare(e.jid!);
    if (target == null || from == null) return;
    final mine = e.outgoing;
    final chatId = mine
        ? (e.to == null ? null : XmppChatRepository._bare(e.to!))
        : from;
    if (chatId == null) return;
    if (!mine && (from == selfJid || _isBlocked(from))) return;
    final sender = mine ? selfJid : from;
    final at = e.timestampMs == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(e.timestampMs!.toInt());
    switch (e.kind) {
      case XmppEventKind.correction:
        _applyCorrection(
          chatId,
          target,
          e.text ?? '',
          mine: mine,
          sender: sender,
        );
      case XmppEventKind.retraction:
        _applyRetraction(chatId, target, mine: mine, sender: sender);
      case XmppEventKind.reaction:
        _applyReaction(
          chatId,
          target,
          e.items,
          mine: mine,
          sender: sender,
          at: at,
        );
      default:
        break;
    }
  }
}
