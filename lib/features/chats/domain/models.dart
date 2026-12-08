/// Chat domain models. Plain immutable classes; the XMPP layer maps stanzas
/// into these, the UI only ever sees these.
library;

import 'dart:typed_data';

import '../../attachments/domain/attachment.dart';

enum ChatKind { direct, group }

/// Matches the WhatsApp-style ticks: one when the server accepts, two when
/// delivered, blue when read.
enum MessageStatus { sending, sent, delivered, read, failed }

class Contact {
  const Contact({
    required this.jid,
    required this.name,
    this.online = false,
    this.lastSeen,
    this.avatar,
    this.blocked = false,
  });

  final String jid;
  final String name;
  final bool online;
  final DateTime? lastSeen;

  /// Their profile photo, when known.
  final Uint8List? avatar;

  /// We blocked them.
  final bool blocked;
}

class Message {
  const Message({
    required this.id,
    required this.chatId,
    required this.senderJid,
    required this.text,
    required this.sentAt,
    required this.outgoing,
    this.status = MessageStatus.sent,
    this.replyTo,
    this.error,
    this.undecryptable = false,
    this.edited = false,
    this.attachment,
    this.deleted = false,
    this.reactions = const {},
    this.myReactions = const [],
  });

  final String id;
  final String chatId;
  final String senderJid;
  final String text;
  final DateTime sentAt;
  final bool outgoing;
  final MessageStatus status;

  /// Id of the message this one replies to.
  final String? replyTo;

  /// Why sending failed (shown under a [MessageStatus.failed] message).
  final String? error;

  /// An encrypted message that could not be opened; [text] is a
  /// placeholder.
  final bool undecryptable;

  /// The sender corrected the text.
  final bool edited;

  /// A file sent with this message; [text] then holds its name.
  final Attachment? attachment;

  /// The sender deleted it for everyone; [text] is empty.
  final bool deleted;

  /// Other people's reactions: each sender's current set (XEP-0444: the
  /// latest set replaces the earlier one).
  final Map<String, List<String>> reactions;

  /// Our own reactions (from this or another of our devices).
  final List<String> myReactions;

  /// A plain text message (no file, not deleted, decrypted).
  bool get isText => attachment == null && !deleted && !undecryptable;

  /// Each emoji with how many people chose it and whether we did, in the
  /// order they were first used (ours first).
  List<ReactionCount> get reactionCounts {
    final counts = <String, int>{};
    for (final e in myReactions) {
      counts[e] = (counts[e] ?? 0) + 1;
    }
    for (final set in reactions.values) {
      for (final e in set) {
        counts[e] = (counts[e] ?? 0) + 1;
      }
    }
    return [
      for (final e in counts.entries)
        ReactionCount(e.key, e.value, mine: myReactions.contains(e.key)),
    ];
  }

  /// This message deleted for everyone: no text, file or reactions.
  Message asDeleted() => Message(
    id: id,
    chatId: chatId,
    senderJid: senderJid,
    text: '',
    sentAt: sentAt,
    outgoing: outgoing,
    status: status,
    deleted: true,
  );

  Message copyWith({
    MessageStatus? status,
    String? text,
    String? error,
    bool clearError = false,
    bool? edited,
    Attachment? attachment,
    Map<String, List<String>>? reactions,
    List<String>? myReactions,
  }) => Message(
    id: id,
    chatId: chatId,
    senderJid: senderJid,
    text: text ?? this.text,
    sentAt: sentAt,
    outgoing: outgoing,
    status: status ?? this.status,
    replyTo: replyTo,
    error: clearError ? null : error ?? this.error,
    undecryptable: undecryptable,
    edited: edited ?? this.edited,
    attachment: attachment ?? this.attachment,
    deleted: deleted,
    reactions: reactions ?? this.reactions,
    myReactions: myReactions ?? this.myReactions,
  );
}

/// One reaction chip: [emoji] chosen by [count] people, [mine] when we are
/// one of them.
class ReactionCount {
  const ReactionCount(this.emoji, this.count, {this.mine = false});

  final String emoji;
  final int count;
  final bool mine;

  @override
  bool operator ==(Object other) =>
      other is ReactionCount &&
      other.emoji == emoji &&
      other.count == count &&
      other.mine == mine;

  @override
  int get hashCode => Object.hash(emoji, count, mine);

  @override
  String toString() => '$emoji×$count${mine ? ' (mine)' : ''}';
}

class Chat {
  const Chat({
    required this.id,
    required this.kind,
    required this.title,
    this.peer,
    this.memberCount = 2,
    this.lastMessage,
    this.unreadCount = 0,
    this.typing = false,
    this.muted = false,
    this.encrypted,
    this.safetyNumberChanged = false,
  });

  final String id;
  final ChatKind kind;
  final String title;

  /// The other person in a [ChatKind.direct] chat.
  final Contact? peer;
  final int memberCount;
  final Message? lastMessage;
  final int unreadCount;
  final bool typing;
  final bool muted;

  /// True: end-to-end encrypted (phone sign-in). False: plain text (the
  /// developer password sign-in), labelled as such. Null: sample data.
  final bool? encrypted;

  /// The peer's safety number changed: sending pauses until the user
  /// accepts the new one.
  final bool safetyNumberChanged;

  DateTime? get lastActivity => lastMessage?.sentAt;

  Chat withPeer(Contact peer, {String? title}) => Chat(
    id: id,
    kind: kind,
    title: title ?? this.title,
    peer: peer,
    memberCount: memberCount,
    lastMessage: lastMessage,
    unreadCount: unreadCount,
    typing: typing,
    muted: muted,
    encrypted: encrypted,
    safetyNumberChanged: safetyNumberChanged,
  );

  /// This chat with [lastMessage] (null when its last message was removed).
  Chat withLastMessage(Message? lastMessage) => Chat(
    id: id,
    kind: kind,
    title: title,
    peer: peer,
    memberCount: memberCount,
    lastMessage: lastMessage,
    unreadCount: unreadCount,
    typing: typing,
    muted: muted,
    encrypted: encrypted,
    safetyNumberChanged: safetyNumberChanged,
  );

  Chat copyWith({
    Message? lastMessage,
    int? unreadCount,
    bool? typing,
    bool? safetyNumberChanged,
  }) => Chat(
    id: id,
    kind: kind,
    title: title,
    peer: peer,
    memberCount: memberCount,
    lastMessage: lastMessage ?? this.lastMessage,
    unreadCount: unreadCount ?? this.unreadCount,
    typing: typing ?? this.typing,
    muted: muted,
    encrypted: encrypted,
    safetyNumberChanged: safetyNumberChanged ?? this.safetyNumberChanged,
  );
}
