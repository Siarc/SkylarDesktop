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

  Message copyWith({
    MessageStatus? status,
    String? text,
    String? error,
    bool clearError = false,
    bool? edited,
    Attachment? attachment,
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
  );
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
