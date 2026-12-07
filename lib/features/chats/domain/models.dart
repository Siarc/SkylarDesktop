/// Chat domain models. Plain immutable classes; the XMPP layer maps stanzas
/// into these, the UI only ever sees these.
library;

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
  });

  final String jid;
  final String name;
  final bool online;
  final DateTime? lastSeen;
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
  });

  final String id;
  final String chatId;
  final String senderJid;
  final String text;
  final DateTime sentAt;
  final bool outgoing;
  final MessageStatus status;

  Message copyWith({MessageStatus? status}) => Message(
    id: id,
    chatId: chatId,
    senderJid: senderJid,
    text: text,
    sentAt: sentAt,
    outgoing: outgoing,
    status: status ?? this.status,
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

  DateTime? get lastActivity => lastMessage?.sentAt;

  Chat withPeer(Contact peer) => Chat(
    id: id,
    kind: kind,
    title: title,
    peer: peer,
    memberCount: memberCount,
    lastMessage: lastMessage,
    unreadCount: unreadCount,
    typing: typing,
    muted: muted,
  );

  Chat copyWith({Message? lastMessage, int? unreadCount, bool? typing}) => Chat(
    id: id,
    kind: kind,
    title: title,
    peer: peer,
    memberCount: memberCount,
    lastMessage: lastMessage ?? this.lastMessage,
    unreadCount: unreadCount ?? this.unreadCount,
    typing: typing ?? this.typing,
    muted: muted,
  );
}
