import '../domain/models.dart';

/// Everything the chat UI needs. The mock below backs it today; the real
/// implementation will sit on xmpp-rs + the Rust core (via
/// flutter_rust_bridge) and keep the same shape.
abstract interface class ChatRepository {
  /// All chats, most recent activity first. Emits on every change.
  Stream<List<Chat>> watchChats();

  /// Messages of one chat, oldest first. Emits on every change.
  Stream<List<Message>> watchMessages(String chatId);

  Future<void> sendText(String chatId, String text);

  /// Sends the file at [path], end-to-end encrypted (docs/E2EE_ATTACHMENTS.md).
  /// Progress and failures show on the message's attachment.
  Future<void> sendFile(String chatId, String path);

  /// Downloads and decrypts the file of message [messageId].
  Future<void> downloadAttachment(String chatId, String messageId);

  /// Retries a failed upload, send or download.
  Future<void> retryAttachment(String chatId, String messageId);

  /// Cancels a running upload or download.
  void cancelAttachment(String chatId, String messageId);

  /// Makes sure a direct chat with [jid] exists and returns its id.
  String openDirectChat(String jid);

  /// Marks the chat read and, where the transport supports it, tells the
  /// sender (read marker).
  Future<void> markRead(String chatId);

  /// Our own typing state in [chatId], for the other side's indicator.
  void setTyping(String chatId, bool typing);

  /// Accepts the peer's new safety number after a "safety number changed"
  /// notice in [chatId]; sending resumes.
  Future<void> acceptSafetyNumberChange(String chatId);

  void dispose();
}
