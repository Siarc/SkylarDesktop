import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/config/dev_config.dart';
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

/// Real chats over XMPP after a developer sign-in, sample chats otherwise.
final chatRepositoryProvider = Provider<ChatRepository>((ref) {
  final account = ref.watch(_xmppAccountProvider);
  final ChatRepository repo = account == null
      ? MockChatRepository()
      : XmppChatRepository(
          transport: ref.read(xmppControllerProvider.notifier),
          selfJid: account,
          contacts: DevConfig.devContacts,
        );
  ref.onDispose(repo.dispose);
  return repo;
});

final chatsProvider = StreamProvider<List<Chat>>(
  (ref) => ref.watch(chatRepositoryProvider).watchChats(),
);

final messagesProvider = StreamProvider.family<List<Message>, String>(
  (ref, chatId) => ref.watch(chatRepositoryProvider).watchMessages(chatId),
);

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
