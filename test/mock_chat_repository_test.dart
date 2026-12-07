import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:skylar_desktop/features/chats/data/mock_chat_repository.dart';
import 'package:skylar_desktop/features/chats/domain/models.dart';

void main() {
  late MockChatRepository repo;

  setUp(() {
    repo = MockChatRepository(
      tickDelay: const Duration(milliseconds: 5),
      autoReply: false,
    );
  });
  tearDown(() => repo.dispose());

  test('chats are sorted by most recent activity', () async {
    final chats = await repo.watchChats().first;
    expect(chats, isNotEmpty);
    for (var i = 1; i < chats.length; i++) {
      final a = chats[i - 1].lastActivity, b = chats[i].lastActivity;
      if (a != null && b != null) expect(a.isAfter(b) || a == b, isTrue);
    }
  });

  test('a sent message walks through sending, sent, delivered, read', () async {
    final seen = <MessageStatus>[];
    final done = Completer<void>();
    final sub = repo.watchMessages('c2').listen((msgs) {
      final last = msgs.last;
      if (last.text == 'hi' && (seen.isEmpty || seen.last != last.status)) {
        seen.add(last.status);
        if (last.status == MessageStatus.read && !done.isCompleted) {
          done.complete();
        }
      }
    });

    await repo.sendText('c2', '  hi  ');
    await done.future.timeout(const Duration(seconds: 5));
    await sub.cancel();

    expect(seen, [
      MessageStatus.sending,
      MessageStatus.sent,
      MessageStatus.delivered,
      MessageStatus.read,
    ]);
    final chats = await repo.watchChats().first;
    expect(chats.first.id, 'c2', reason: 'chat moves to the top');
  });

  test('blank messages are ignored and markRead clears unread', () async {
    await repo.sendText('c1', '   ');
    var c1 = (await repo.watchChats().first).firstWhere((c) => c.id == 'c1');
    expect(c1.lastMessage?.text, isNot('   '));
    expect(c1.unreadCount, greaterThan(0));

    await repo.markRead('c1');
    c1 = (await repo.watchChats().first).firstWhere((c) => c.id == 'c1');
    expect(c1.unreadCount, 0);
  });
}
