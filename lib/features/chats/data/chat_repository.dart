import '../domain/models.dart';

/// Everything the chat UI needs. The mock below backs it today; the real
/// implementation will sit on xmpp-rs + the Rust core (via
/// flutter_rust_bridge) and keep the same shape.
abstract interface class ChatRepository {
  /// All chats, most recent activity first. Emits on every change.
  Stream<List<Chat>> watchChats();

  /// Messages of one chat, oldest first. Emits on every change.
  Stream<List<Message>> watchMessages(String chatId);

  /// Sends [text]; with [replyTo] it is a reply to that message.
  Future<void> sendText(String chatId, String text, {String? replyTo});

  /// Replaces the text of our own text message [messageId]; both sides show
  /// it as edited.
  Future<void> editMessage(String chatId, String messageId, String text);

  /// Deletes our own message [messageId] for everyone: both sides show
  /// "This message was deleted".
  Future<void> deleteForEveryone(String chatId, String messageId);

  /// Removes message [messageId] from this device only.
  void deleteForMe(String chatId, String messageId);

  /// Adds our [emoji] reaction to [messageId], or removes it when we had
  /// chosen it already.
  Future<void> toggleReaction(String chatId, String messageId, String emoji);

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

  /// Details of group chat [chatId] (null for a direct chat). Emits on every
  /// change.
  Stream<GroupDetails?> watchGroup(String chatId);

  /// Invitations from people who aren't contacts, waiting for an answer.
  Stream<List<GroupInvite>> watchGroupInvites();

  /// Creates a group chat named [name] with [members] (bare JIDs) and
  /// returns its chat id. Throws [GroupException].
  Future<String> createGroup(String name, List<String> members);

  /// Adds [jids] to group [chatId] (owner or admin). Throws
  /// [GroupException].
  Future<void> addGroupMembers(String chatId, List<String> jids);

  /// Removes [jid] from group [chatId] (owner or admin). Throws
  /// [GroupException].
  Future<void> removeGroupMember(String chatId, String jid);

  /// Leaves group [chatId] on every device and removes the chat.
  Future<void> leaveGroup(String chatId);

  /// Renames group [chatId] (owner or admin). Throws [GroupException].
  Future<void> renameGroup(String chatId, String name);

  /// Joins the group of a pending invitation.
  Future<void> acceptGroupInvite(String room);

  /// Turns down a pending invitation.
  Future<void> declineGroupInvite(String room);

  /// Accepts the peer's new safety number after a "safety number changed"
  /// notice in [chatId]; sending resumes.
  Future<void> acceptSafetyNumberChange(String chatId);

  void dispose();
}
