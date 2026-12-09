// Group chats against the dev ejabberd (developer password sign-in, plain
// groupchat messages): create a room, invite, both send, member list,
// leave, through the real XmppController and chat repository.
//
//   flutter test integration_test/group_chat_test.dart -d macos \
//     --dart-define-from-file=config/dev.json
//
// Uses the dev accounts tonmoy and topu (password sign-in, debug builds
// only) and the server's MUC service; skips itself when no dev XMPP server
// is configured. The room it creates is destroyed at the end. Encrypted
// groups are covered by test/xmpp_chat_group_e2ee_test.dart (real Rust
// core, fake server) and the steps in phone_sign_in_test.dart.
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:skylar_desktop/core/config/dev_config.dart';
import 'package:skylar_desktop/features/chats/application/chat_providers.dart';
import 'package:skylar_desktop/features/chats/data/xmpp_chat_repository.dart';
import 'package:skylar_desktop/features/chats/domain/models.dart';
import 'package:skylar_desktop/features/xmpp/archive_cursor_store.dart';
import 'package:skylar_desktop/features/xmpp/outbox_store.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_controller.dart';
import 'package:skylar_desktop/src/rust/frb_generated.dart';

/// One signed-in account: its own session, outbox and archive cursors.
class _Account {
  _Account(this.user)
    : container = ProviderContainer(
        overrides: [
          outboxStoreProvider.overrideWithValue(MemoryOutboxStore()),
          archiveCursorStoreProvider.overrideWithValue(
            MemoryArchiveCursorStore(),
          ),
        ],
      ) {
    container.listen(xmppControllerProvider, (_, _) {});
    container.listen(chatRepositoryProvider, (_, _) {});
  }

  final String user;
  final ProviderContainer container;

  String get jid => '$user@${DevConfig.xmppDomain}';

  XmppController get xmpp => container.read(xmppControllerProvider.notifier);

  XmppChatRepository get chats =>
      container.read(chatRepositoryProvider) as XmppChatRepository;

  Future<List<Message>> messages(String chatId) =>
      chats.watchMessages(chatId).first;

  Future<GroupDetails?> group(String chatId) => chats.watchGroup(chatId).first;

  Future<Chat?> chat(String chatId) async {
    for (final c in await chats.watchChats().first) {
      if (c.id == chatId) return c;
    }
    return null;
  }

  Future<void> signIn() =>
      xmpp.signIn(username: user, password: 'pass1234', resource: 'groups');

  void dispose() {
    xmpp.signOut();
    container.dispose();
  }
}

Future<void> _until(
  FutureOr<bool> Function() check,
  String what, {
  Duration timeout = const Duration(seconds: 20),
}) async {
  final end = DateTime.now().add(timeout);
  while (!await check()) {
    if (DateTime.now().isAfter(end)) fail('timed out waiting for $what');
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => RustLib.init());

  test(
    'create a group, invite, both send, members, leave',
    () async {
      final owner = _Account('tonmoy');
      final guest = _Account('topu');
      String? room;
      try {
        await owner.signIn();
        await guest.signIn();
        expect(await owner.xmpp.mucService(), isNotNull);

        room = await owner.chats.createGroup('Integration group', [guest.jid]);
        final id = room;
        expect((await owner.chat(id))!.kind, ChatKind.group);
        expect((await owner.chat(id))!.encrypted, isFalse);
        expect((await owner.group(id))!.myRole, GroupRole.owner);

        // A dev contact's invitation is accepted on its own; otherwise it
        // waits, and the guest accepts it.
        await _until(() async {
          final invites = await guest.chats.watchGroupInvites().first;
          if (invites.any((i) => i.room == id)) {
            await guest.chats.acceptGroupInvite(id);
          }
          return (await guest.group(id))?.joined ?? false;
        }, 'the guest in the room');

        await owner.chats.sendText(id, 'hello from the owner');
        await _until(
          () async => (await guest.messages(id)).any(
            (m) => m.text == 'hello from the owner' && m.senderJid == owner.jid,
          ),
          'the owner\'s message at the guest',
        );
        await guest.chats.sendText(id, 'hello from the guest');
        await _until(
          () async =>
              (await owner.messages(id))
                  .any((m) => m.text == 'hello from the guest' && !m.outgoing),
          'the guest\'s message at the owner',
        );
        // Each side holds its own message once (the room's echo merged).
        expect(
          (await owner.messages(id))
              .where((m) => m.text == 'hello from the owner'),
          hasLength(1),
        );
        // The owner's message reached the server (ack).
        await _until(
          () async =>
              (await owner.messages(id))
                  .any((m) => m.outgoing && m.status == MessageStatus.sent),
          'the server ack',
        );

        await _until(() async {
          final members = (await owner.group(id))!.members;
          return members.any((m) => m.jid == guest.jid) &&
              members.any((m) => m.isSelf && m.role == GroupRole.owner);
        }, 'both in the owner\'s member list');
        await _until(
          () async =>
              (await guest.group(id))!.members.any((m) => m.jid == owner.jid),
          'the owner in the guest\'s member list',
        );

        await guest.chats.leaveGroup(id);
        expect(await guest.chat(id), isNull);
        await _until(
          () async =>
              !(await owner.group(id))!.members.any((m) => m.jid == guest.jid),
          'the guest gone from the owner\'s member list',
        );
      } finally {
        final id = room;
        if (id != null) {
          // Clean up: destroy the room and drop both bookmarks.
          await owner.xmpp.destroyRoom(id).catchError((Object _) {});
          await owner.xmpp.removeBookmark(id).catchError((Object _) {});
          await guest.xmpp.removeBookmark(id).catchError((Object _) {});
        }
        owner.dispose();
        guest.dispose();
      }
    },
    skip: DevConfig.xmppHost == null ? 'no dev XMPP server configured' : false,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
