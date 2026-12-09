import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/config/dev_config.dart';
import '../../contacts/application/contacts_controller.dart';
import '../../attachments/application/attachment_service.dart';
import '../../attachments/application/xmpp_upload_slots.dart';
import '../../attachments/data/image_preview.dart';
import '../../e2ee/application/e2ee_messenger.dart';
import '../../xmpp/xmpp_controller.dart';
import '../data/chat_repository.dart';
import '../data/xmpp_chat_repository.dart';
import '../data/mock_chat_repository.dart';
import '../domain/models.dart';

/// The signed-in XMPP account, or null. Stays set while reconnecting so the
/// chats survive a dropped link.
final _xmppAccountProvider = Provider<String?>(
  (ref) => ref.watch(
    xmppControllerProvider.select(
      (s) => switch (s) {
        XmppOnline(:final account) => account,
        XmppConnecting(:final account, reconnecting: true) => account,
        _ => null,
      },
    ),
  ),
);

/// The encrypted envelope for [account], or null when [account] is not the
/// phone-signed-in account (the developer password sign-in).
final _e2eeForAccountProvider = Provider.family<E2eeMessenger?, String>((
  ref,
  account,
) {
  final messenger = ref.watch(e2eeMessengerProvider);
  return messenger != null && messenger.ownUser == account ? messenger : null;
});

/// Details of group chat [chatId]; null for a direct chat.
final groupDetailsProvider = StreamProvider.family<GroupDetails?, String>(
  (ref, chatId) => ref.watch(chatRepositoryProvider).watchGroup(chatId),
);

/// Invitations to group chats waiting for the user's answer.
final groupInvitesProvider = StreamProvider<List<GroupInvite>>(
  (ref) => ref.watch(chatRepositoryProvider).watchGroupInvites(),
);

/// Real chats over XMPP once signed in, sample chats otherwise. Phone
/// sign-in: end-to-end encrypted. The developer password sign-in (debug
/// builds): plain text, labelled as such.
final chatRepositoryProvider = Provider<ChatRepository>((ref) {
  final account = ref.watch(_xmppAccountProvider);
  final e2ee = account == null
      ? null
      : ref.watch(_e2eeForAccountProvider(account));
  final ChatRepository repo = account == null
      ? MockChatRepository()
      : XmppChatRepository(
          transport: ref.read(xmppControllerProvider.notifier),
          selfJid: account,
          e2ee: e2ee,
          groups: ref.read(xmppControllerProvider.notifier),
          // Phone sign-in: chats come from conversations and contacts. The
          // developer sign-in keeps the fixed dev contacts.
          contacts: e2ee == null ? DevConfig.devContacts : const [],
          isBlocked: (jid) =>
              ref.mounted &&
              ref.read(contactsControllerProvider).isBlocked(jid),
          // The developer sign-in has no roster of its own: its fixed dev
          // contacts count as contacts.
          isContact: (jid) =>
              ref.mounted &&
              (ref.read(contactsControllerProvider).roster.containsKey(jid) ||
                  (e2ee == null && DevConfig.devContacts.contains(jid))),
          attachments: e2ee == null
              ? null
              : ref.watch(attachmentServiceProvider),
          imagePreview: readImagePreview,
          log: (line) {
            if (ref.mounted) ref.read(xmppLogProvider.notifier).add(line);
          },
        );
  ref.onDispose(repo.dispose);
  return repo;
});

/// Encrypted file transfers over the signed-in XMPP connection.
final attachmentServiceProvider = Provider<AttachmentService>((ref) {
  final service = AttachmentService(
    slots: XmppUploadSlots(ref.read(xmppControllerProvider.notifier)),
  );
  ref.onDispose(service.http.close);
  return service;
});

/// The chats, with each direct chat's title, photo, presence and "last
/// seen" taken from contacts (roster and profiles) where known.
final chatsProvider = StreamProvider<List<Chat>>((ref) {
  final contacts = ref.watch(contactsControllerProvider);
  final chats = ref.watch(chatRepositoryProvider).watchChats();
  if (!contacts.enabled) return chats;
  return chats.map(
    (list) => [for (final c in list) withContactInfo(c, contacts)],
  );
});

/// [chat] with its peer's contact details.
Chat withContactInfo(Chat chat, ContactsState contacts) {
  final peer = chat.peer;
  if (chat.kind != ChatKind.direct || peer == null) return chat;
  final jid = peer.jid;
  final view = contacts.viewOf(jid);
  final hasPresence =
      contacts.presence.containsKey(jid) ||
      contacts.lastSeen.containsKey(jid) ||
      (contacts.roster[jid]?.seesThem ?? false);
  return chat.withPeer(
    Contact(
      jid: jid,
      name: view.name,
      online: hasPresence ? view.online : peer.online,
      lastSeen: view.online ? null : (view.lastSeen ?? peer.lastSeen),
      avatar: view.avatar,
      blocked: view.blocked,
    ),
    title: view.name,
  );
}

/// Messages of one chat; incoming ones from a blocked contact are hidden.
final messagesProvider = StreamProvider.family<List<Message>, String>((
  ref,
  chatId,
) {
  final blocked = ref.watch(
    contactsControllerProvider.select((s) => s.isBlocked(chatId)),
  );
  final messages = ref.watch(chatRepositoryProvider).watchMessages(chatId);
  if (!blocked) return messages;
  return messages.map(
    (list) => [
      for (final m in list)
        if (m.outgoing) m,
    ],
  );
});

/// One chat by id, derived from [chatsProvider].
final chatProvider = Provider.family<Chat?, String>((ref, chatId) {
  final chats = ref.watch(chatsProvider).value ?? const <Chat>[];
  for (final c in chats) {
    if (c.id == chatId) return c;
  }
  return null;
});

class ChatSearchQuery extends Notifier<String> {
  @override
  String build() => '';

  void set(String value) => state = value;
}

final chatSearchQueryProvider = NotifierProvider<ChatSearchQuery, String>(
  ChatSearchQuery.new,
);

enum ChatFilter { all, unread, groups }

class ChatFilterController extends Notifier<ChatFilter> {
  @override
  ChatFilter build() => ChatFilter.all;

  void set(ChatFilter value) => state = value;
}

final chatFilterProvider = NotifierProvider<ChatFilterController, ChatFilter>(
  ChatFilterController.new,
);

final filteredChatsProvider = Provider<AsyncValue<List<Chat>>>((ref) {
  final query = ref.watch(chatSearchQueryProvider).trim().toLowerCase();
  final filter = ref.watch(chatFilterProvider);
  return ref
      .watch(chatsProvider)
      .whenData(
        (chats) => [
          for (final c in chats)
            if ((query.isEmpty || c.title.toLowerCase().contains(query)) &&
                switch (filter) {
                  ChatFilter.all => true,
                  ChatFilter.unread => c.unreadCount > 0,
                  ChatFilter.groups => c.kind == ChatKind.group,
                })
              c,
        ],
      );
});
