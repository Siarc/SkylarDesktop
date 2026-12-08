// Two devices of one account against the dev ejabberd (developer password
// sign-in, plain text): carbons and catch-up from the archive through the
// real XmppController and chat repository.
//
//   flutter test integration_test/multi_device_test.dart -d macos \
//     --dart-define-from-file=config/dev.json
//
// Uses the dev accounts tonmoy and topu (password sign-in, debug builds
// only) and ejabberd archiving every message (mod_mam `default: always`);
// skips itself when no dev XMPP server is configured. The encrypted
// version needs a second device of a phone account, which waits for device
// linking (phase 5); test/xmpp_chat_e2ee_test.dart covers it with the real
// Rust core and a fake server.
import 'dart:async';
import 'dart:math';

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

/// One device: its own XMPP session, outbox and archive cursor.
class _Device {
  _Device(this.user, this.resource)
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
  final String resource;
  final ProviderContainer container;

  String get jid => '$user@${DevConfig.xmppDomain}';

  XmppController get xmpp => container.read(xmppControllerProvider.notifier);

  XmppChatRepository get chats =>
      container.read(chatRepositoryProvider) as XmppChatRepository;

  Future<List<Message>> messages(String chatId) =>
      chats.watchMessages(chatId).first;

  Future<void> signIn() async {
    await xmpp.signIn(username: user, password: 'pass1234', resource: resource);
    // Let carbons be enabled before anything is sent.
    await Future<void>.delayed(const Duration(seconds: 1));
  }

  List<String> get log => [
    for (final entry in container.read(xmppLogProvider)) entry.text,
  ];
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
    'a second device sees our sent messages and catches up after a break',
    () async {
      final run = Random.secure().nextInt(1 << 30);
      final desk = _Device('tonmoy', 'md-desk-$run');
      final laptop = _Device('tonmoy', 'md-laptop-$run');
      final peer = _Device('topu', 'md-peer-$run');
      for (final d in [desk, laptop, peer]) {
        addTearDown(d.container.dispose);
        addTearDown(d.xmpp.signOut);
        await d.signIn();
      }
      final me = desk.jid;
      final them = peer.jid;

      // Sent on the desk: the laptop shows it as ours (sent carbon).
      final first = 'from the desk $run';
      await desk.chats.sendText(them, first);
      await _until(
        () async => (await laptop.messages(them)).any((m) => m.text == first),
        'the sent carbon on the laptop',
      );
      final copy = (await laptop.messages(them))
          .firstWhere((m) => m.text == first);
      expect(copy.outgoing, isTrue);
      expect(await laptop.messages(me), isEmpty, reason: 'not from us');

      // The peer answers: both devices show it once, as theirs.
      final answer = 'answer $run';
      await peer.chats.sendText(me, answer);
      for (final d in [desk, laptop]) {
        await _until(
          () async => (await d.messages(them)).any((m) => m.text == answer),
          'the answer on ${d.resource}',
        );
        final got = (await d.messages(them)).where((m) => m.text == answer);
        expect(got, hasLength(1));
        expect(got.single.outgoing, isFalse);
      }

      // The laptop goes away; the desk keeps chatting, so the server
      // delivers to the desk and nothing is stored offline for the laptop.
      laptop.xmpp.signOut();
      final missed = 'while the laptop was away $run';
      await peer.chats.sendText(me, missed);
      await _until(
        () async => (await desk.messages(them)).any((m) => m.text == missed),
        'the desk to get it',
      );
      final mine = 'the desk answers $run';
      await desk.chats.sendText(them, mine);
      await _until(
        () async => (await peer.messages(me)).any((m) => m.text == mine),
        'the peer to get it',
      );

      // Back on the laptop: a fresh session catches up from the archive.
      await laptop.signIn();
      await _until(
        () async =>
            (await laptop.messages(them)).any((m) => m.text == missed) &&
            (await laptop.messages(them)).any((m) => m.text == mine),
        'the catch-up',
      );
      final list = await laptop.messages(them);
      expect(list.where((m) => m.text == missed).single.outgoing, isFalse);
      expect(list.where((m) => m.text == mine).single.outgoing, isTrue);
      expect(laptop.log, contains(startsWith('Caught up ')));
    },
    skip: DevConfig.xmppHost == null ? 'no dev XMPP server configured' : false,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
