import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/chat_repository.dart';
import '../data/mock_chat_repository.dart';
import '../domain/models.dart';

final chatRepositoryProvider = Provider<ChatRepository>((ref) {
  final repo = MockChatRepository();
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

final filteredChatsProvider = Provider<AsyncValue<List<Chat>>>((ref) {
  final query = ref.watch(chatSearchQueryProvider).trim().toLowerCase();
  return ref
      .watch(chatsProvider)
      .whenData(
        (chats) => query.isEmpty
            ? chats
            : chats
                  .where((c) => c.title.toLowerCase().contains(query))
                  .toList(),
      );
});
