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

  Future<void> markRead(String chatId);

  void dispose();
}
