// Group chats against the dev ejabberd (developer password sign-in, plain
// groupchat messages) with three members: create a room, invite two, all
// send, member lists, removal by the owner, leaving (the leave
// announcement), and refused rejoins, through the real XmppController and
// chat repository.
//
//   flutter test integration_test/group_chat_test.dart -d macos \
//     --dart-define-from-file=config/dev.json
//
// Uses the dev accounts tonmoy, topu and alice (password sign-in, debug
// builds only) and the server's MUC service; skips itself when no dev XMPP server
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
  _Account(this.user, this.tag)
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

  /// This run's tag: the resource, so stale sessions of earlier runs
  /// don't collide with this one.
  final String tag;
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

  Future<void> signIn() => xmpp.signIn(
    username: user,
    password: 'pass1234',
    resource: 'groups-$tag',
  );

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
    'three members: create, invite, all send, members, remove, leave',
    () async {
      // A tag of this run: stale resources of earlier, killed runs can
      // still be online, so everything checked carries it.
      final tag = DateTime.now().millisecondsSinceEpoch.toRadixString(36);
      final owner = _Account('tonmoy', tag);
      final guest = _Account('topu', tag);
      final third = _Account('alice', tag);
      final all = [owner, guest, third];
      String? room;
      try {
        for (final a in all) {
          await a.signIn();
        }
        expect(await owner.xmpp.mucService(), isNotNull);

        room = await owner.chats.createGroup('Integration $tag', [
          guest.jid,
          third.jid,
        ]);
        final id = room;
        expect((await owner.chat(id))!.kind, ChatKind.group);
        expect((await owner.chat(id))!.encrypted, isFalse);
        expect((await owner.group(id))!.myRole, GroupRole.owner);

        // A dev contact's invitation is accepted on its own; otherwise it
        // waits, and the member accepts it.
        for (final a in [guest, third]) {
          await _until(() async {
            final invites = await a.chats.watchGroupInvites().first;
            if (invites.any((i) => i.room == id)) {
              await a.chats.acceptGroupInvite(id);
            }
            return (await a.group(id))?.joined ?? false;
          }, '${a.user} in the room');
        }

        // Everyone is in everyone's member list.
        for (final a in all) {
          await _until(() async {
            final members = (await a.group(id))!.members;
            return all.every((b) => members.any((m) => m.jid == b.jid));
          }, 'all three in ${a.user}\'s member list');
        }
        expect(
          (await owner.group(id))!.members.firstWhere((m) => m.isSelf).role,
          GroupRole.owner,
        );

        // All three send; each gets the other two's message exactly once,
        // with the right sender, and holds its own once.
        String text(_Account a) => 'hello from ${a.user} $tag';
        for (final a in all) {
          await a.chats.sendText(id, text(a));
        }
        for (final a in all) {
          await _until(() async {
            final list = await a.messages(id);
            return all.every((b) => list.any((m) => m.text == text(b)));
          }, 'every message at ${a.user}');
        }
        // Let late duplicates (the room's echo, catch-up) arrive.
        await Future<void>.delayed(const Duration(seconds: 2));
        for (final a in all) {
          final list = await a.messages(id);
          for (final b in all) {
            final got = list.where((m) => m.text == text(b)).toList();
            expect(got, hasLength(1), reason: '${b.user} at ${a.user}');
            expect(got.single.outgoing, identical(a, b));
            expect(got.single.senderJid, b.jid);
            if (!identical(a, b)) expect(got.single.senderName, b.user);
          }
        }
        // The owner's message reached the server (ack).
        await _until(
          () async => (await owner.messages(id)).any(
            (m) => m.text == text(owner) && m.status == MessageStatus.sent,
          ),
          'the server ack',
        );

        // The owner removes the third member: she is out and gets nothing
        // more.
        await owner.chats.removeGroupMember(id, third.jid);
        await _until(
          () async => (await third.group(id))?.removed ?? false,
          'the third member removed',
        );
        expect(await _serverMembers(owner, id), isNot(contains(third.jid)));
        final afterRemoval = 'after the removal $tag';
        await owner.chats.sendText(id, afterRemoval);
        await _until(
          () async =>
              (await guest.messages(id)).any((m) => m.text == afterRemoval),
          'the guest still gets messages',
        );
        await Future<void>.delayed(const Duration(seconds: 2));
        expect(
          (await third.messages(id)).where((m) => m.text == afterRemoval),
          isEmpty,
        );
        // Her attempt to join again is refused (members-only room).
        await expectLater(
          third.xmpp.joinRoom(id, 'alice'),
          throwsA(predicate((e) => '$e'.contains('registration-required'))),
        );

        // The guest leaves: their announcement makes the owner's device
        // remove their membership on the server.
        await guest.chats.leaveGroup(id);
        expect(await guest.chat(id), isNull);
        await _until(
          () async =>
              !(await owner.group(id))!.members.any((m) => m.jid == guest.jid),
          'the guest gone from the owner\'s member list',
        );
        await _until(
          () async => (await owner.messages(id)).any(
            (m) =>
                m.groupEvent == GroupEvent.memberLeft &&
                m.senderJid == guest.jid,
          ),
          'the "left the group" line at the owner',
        );
        await _until(
          () async => !(await _serverMembers(owner, id)).contains(guest.jid),
          'the guest removed on the server',
        );
        await expectLater(
          guest.xmpp.joinRoom(id, 'topu'),
          throwsA(predicate((e) => '$e'.contains('registration-required'))),
        );
      } finally {
        final id = room;
        if (id != null) {
          // Clean up: destroy the room and drop the bookmarks.
          await owner.xmpp.destroyRoom(id).catchError((Object _) {});
          for (final a in all) {
            await a.xmpp.removeBookmark(id).catchError((Object _) {});
          }
        }
        for (final a in all) {
          a.dispose();
        }
      }
    },
    skip: DevConfig.xmppHost == null ? 'no dev XMPP server configured' : false,
    timeout: const Timeout(Duration(minutes: 3)),
  );
}

/// The room's member list as the server holds it (bare JIDs).
Future<List<String>> _serverMembers(_Account a, String room) async => [
  for (final m in await a.xmpp.roomMembers(room)) m.jid.split('/').first,
];
