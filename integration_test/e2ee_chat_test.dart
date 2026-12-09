// Encrypted chat between two phone-signed-in accounts over the real dev
// server: the Skylar server (sign-in, key directory), ejabberd (XMPP with
// device tokens) and the Rust core. A writes to B, B gets the decrypted
// text, B's encrypted delivery receipt and read marker reach A, B replies.
// The stanzas on the wire carry only the envelope and the fixed fallback
// body, never the text.
//
//   flutter test integration_test/e2ee_chat_test.dart -d macos \
//     --dart-define-from-file=config/dev.json
//
// Needs SKYLAR_SERVER_URL, SKYLAR_SERVER_READ_TOKEN, SKYLAR_DEV_OTP_CODE and
// SKYLAR_XMPP_HOST; skips itself without them. Each run creates two
// accounts (+88019 and 8 random digits) and removes their devices at the
// end.
import 'dart:async';
import 'dart:math';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:skylar_desktop/core/config/dev_config.dart';
import 'package:skylar_desktop/features/account/application/account_controller.dart';
import 'package:skylar_desktop/features/account/data/session_store.dart';
import 'package:skylar_desktop/features/chats/application/chat_providers.dart';
import 'package:skylar_desktop/features/chats/data/xmpp_chat_repository.dart';
import 'package:skylar_desktop/features/chats/domain/models.dart';
import 'package:skylar_desktop/features/e2ee/data/e2ee_store.dart';
import 'package:skylar_desktop/features/e2ee/data/envelope_xml.dart';
import 'package:skylar_desktop/features/xmpp/outbox_store.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_client.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_controller.dart';
import 'package:skylar_desktop/src/rust/frb_generated.dart';

String _randomTestNumber() {
  final r = Random.secure();
  return '+88019${List.generate(8, (_) => r.nextInt(10)).join()}';
}

/// One phone account on its own in-memory session, E2ee and outbox stores,
/// online over XMPP with its device token.
class _Account {
  _Account()
    : container = ProviderContainer(
        overrides: [
          sessionStoreProvider.overrideWithValue(MemorySessionStore()),
          e2eeStoreProvider.overrideWithValue(MemoryE2eeStore()),
          outboxStoreProvider.overrideWithValue(MemoryOutboxStore()),
        ],
      ) {
    container.listen(accountControllerProvider, (_, _) {});
    container.listen(xmppControllerProvider, (_, _) {});
  }

  final ProviderContainer container;

  /// Every raw XMPP event this account's connection reported.
  final events = <XmppEvent>[];
  StreamSubscription<XmppEvent>? _tap;

  AccountController get controller =>
      container.read(accountControllerProvider.notifier);
  AccountSignedIn get signedIn =>
      container.read(accountControllerProvider) as AccountSignedIn;
  String get jid => signedIn.jid;

  XmppChatRepository get chats =>
      container.read(chatRepositoryProvider) as XmppChatRepository;

  Future<List<Message>> messages(String chatId) =>
      chats.watchMessages(chatId).first;

  Future<Message?> last(String chatId) async {
    final list = await messages(chatId);
    return list.isEmpty ? null : list.last;
  }

  Future<void> signIn() async {
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(container.read(accountControllerProvider), isA<AccountSignedOut>());
    for (var attempt = 0; attempt < 3; attempt++) {
      await controller.requestCode(_randomTestNumber());
      try {
        await controller.verifyCode(DevConfig.devOtpCode!);
        return;
      } on AccountExistsException {
        controller.changeNumber();
      }
    }
    fail('three random numbers were taken');
  }

  Future<void> waitOnline() async {
    final end = DateTime.now().add(const Duration(seconds: 20));
    while (container.read(xmppControllerProvider) is! XmppOnline) {
      final s = container.read(xmppControllerProvider);
      if (s is XmppFailed) fail('XMPP sign-in failed: ${s.message}');
      if (DateTime.now().isAfter(end)) fail('XMPP did not come online');
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    _tap = container
        .read(xmppControllerProvider.notifier)
        .events
        .listen(events.add);
    // Keep the chat repository (and so the decrypting messenger) alive.
    container.listen(chatRepositoryProvider, (_, _) {});
  }

  List<String> get log => [
    for (final entry in container.read(xmppLogProvider)) entry.text,
  ];

  Future<void> close() async {
    await _tap?.cancel();
  }
}

Future<void> _until(
  FutureOr<bool> Function() check,
  String what, {
  Duration timeout = const Duration(seconds: 30),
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

  final skip =
      !DevConfig.serverConfigured ||
          DevConfig.devOtpCode == null ||
          DevConfig.xmppHost == null
      ? 'needs SKYLAR_SERVER_URL, SKYLAR_SERVER_READ_TOKEN, '
            'SKYLAR_DEV_OTP_CODE and SKYLAR_XMPP_HOST'
      : false;

  test(
    'two phone accounts chat end-to-end encrypted over ejabberd',
    () async {
      final a = _Account();
      final b = _Account();
      addTearDown(a.container.dispose);
      addTearDown(b.container.dispose);
      final signedOut = <_Account>{};
      addTearDown(() async {
        // Remove the test devices even when the test failed.
        for (final account in [a, b]) {
          await account.close();
          if (signedOut.contains(account)) continue;
          if (account.container.read(accountControllerProvider)
              is AccountSignedIn) {
            await account.controller.signOut();
          }
        }
      });

      await a.signIn();
      await b.signIn();
      await a.waitOnline();
      await b.waitOnline();
      final aJid = a.jid;
      final bJid = b.jid;
      expect(aJid, isNot(bJid));
      for (final account in [a, b]) {
        final online = account.container.read(xmppControllerProvider);
        expect((online as XmppOnline).account, account.jid);
        expect(account.chats.encrypted, isTrue, reason: 'phone sign-in');
      }

      // --- A -> B ---------------------------------------------------------
      final secret = 'hello B ${Random.secure().nextInt(1 << 30)}';
      await a.chats.sendText(bJid, secret);
      final sent = (await a.last(bJid))!;
      expect(sent.status, isNot(MessageStatus.failed), reason: '${sent.error}');

      await _until(
        () async => (await b.last(aJid))?.text == secret,
        'B to get the text',
      );
      final got = (await b.last(aJid))!;
      expect(got.outgoing, isFalse);
      expect(got.undecryptable, isFalse);
      final chatAtB = (await b.chats.watchChats().first).firstWhere(
        (c) => c.id == aJid,
      );
      expect(chatAtB.encrypted, isTrue);

      // What reached B on the wire: envelopes only.
      final envelopes = b.events.where(
        (e) =>
            e.kind == XmppEventKind.payload &&
            e.namespace == EnvelopeXml.namespace,
      );
      expect(envelopes, isNotEmpty);
      for (final e in envelopes) {
        expect(e.text, startsWith('<skylar-enc'));
        expect(e.text, isNot(contains(secret)));
      }
      expect(
        b.events.where((e) => e.kind == XmppEventKind.message),
        isEmpty,
        reason: 'the fallback body never becomes a plain message',
      );
      expect(
        b.events.where(
          (e) =>
              e.kind == XmppEventKind.delivered ||
              e.kind == XmppEventKind.displayed ||
              e.kind == XmppEventKind.chatState,
        ),
        isEmpty,
      );

      // --- B's encrypted receipt and read marker reach A ------------------
      await _until(
        () async =>
            (await a.last(bJid))!.status.index >= MessageStatus.delivered.index,
        'the delivery receipt',
      );
      await b.chats.markRead(aJid);
      await _until(
        () async => (await a.last(bJid))!.status == MessageStatus.read,
        'the read marker',
      );
      expect(
        a.events.where(
          (e) =>
              e.kind == XmppEventKind.delivered ||
              e.kind == XmppEventKind.displayed,
        ),
        isEmpty,
        reason: 'no plain-text receipts or markers',
      );

      // --- B replies --------------------------------------------------------
      final reply = 'hello A ${Random.secure().nextInt(1 << 30)}';
      final original = (await b.last(aJid))!.id;
      await b.chats.sendText(aJid, reply, replyTo: original);
      await _until(
        () async => (await a.last(bJid))?.text == reply,
        'A to get the reply',
      );
      expect((await a.last(bJid))!.outgoing, isFalse);
      expect((await a.last(bJid))!.replyTo, sent.id, reason: 'a reply (3e)');
      for (final e in a.events.where((e) => e.kind == XmppEventKind.payload)) {
        expect(e.text, isNot(contains(reply)));
      }
      expect(a.events.where((e) => e.kind == XmppEventKind.message), isEmpty);

      // --- 3e: edit, react, delete for everyone, delete for me -----------
      Future<Message?> byId(_Account account, String chat, String id) async {
        final list = await account.chats.watchMessages(chat).first;
        for (final m in list) {
          if (m.id == id) return m;
        }
        return null;
      }

      final edited = 'edited ${Random.secure().nextInt(1 << 30)}';
      await a.chats.editMessage(bJid, sent.id, edited);
      await _until(
        () async => (await byId(b, aJid, sent.id))?.text == edited,
        'B to get the edit',
      );
      expect((await byId(b, aJid, sent.id))!.edited, isTrue);

      final replyId = (await a.last(bJid))!.id;
      await a.chats.toggleReaction(bJid, replyId, '👍');
      await _until(
        () async =>
            (await byId(b, aJid, replyId))?.reactions[aJid]?.contains('👍') ??
            false,
        'B to get the reaction',
      );
      await a.chats.toggleReaction(bJid, replyId, '👍');
      await _until(
        () async => (await byId(b, aJid, replyId))?.reactions.isEmpty ?? false,
        'B to see the reaction removed',
      );

      await a.chats.deleteForEveryone(bJid, sent.id);
      await _until(
        () async => (await byId(b, aJid, sent.id))?.deleted ?? false,
        'B to see the message deleted',
      );
      expect((await byId(b, aJid, sent.id))!.text, isEmpty);

      b.chats.deleteForMe(aJid, replyId);
      expect(await byId(b, aJid, replyId), isNull);
      expect(await byId(a, bJid, replyId), isNotNull, reason: 'local only');

      // None of it went out as plain XEP-0308/0424/0444.
      for (final account in [a, b]) {
        expect(
          account.events.where(
            (e) =>
                e.kind == XmppEventKind.correction ||
                e.kind == XmppEventKind.retraction ||
                e.kind == XmppEventKind.reaction,
          ),
          isEmpty,
        );
      }

      // The connection logs never show the content.
      for (final line in [...a.log, ...b.log]) {
        expect(line, isNot(contains(secret)));
        expect(line, isNot(contains(reply)));
        expect(line, isNot(contains(edited)));
      }

      // --- sign both out --------------------------------------------------
      for (final account in [a, b]) {
        await account.close();
        await account.controller.signOut();
        signedOut.add(account);
        expect(
          account.container.read(accountControllerProvider),
          isA<AccountSignedOut>(),
        );
        expect(
          account.container.read(xmppControllerProvider),
          isA<XmppOffline>(),
        );
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 3)),
  );

  // Written for phase 3f and not yet run against the dev server: run it by
  // hand (it uses phone sign-in, whose code rate limit is shared).
  test(
    'two phone accounts in an end-to-end encrypted group',
    () async {
      final a = _Account();
      final b = _Account();
      addTearDown(a.container.dispose);
      addTearDown(b.container.dispose);
      String? room;
      addTearDown(() async {
        final xmpp = a.container.read(xmppControllerProvider.notifier);
        if (room case final id?) {
          await xmpp.destroyRoom(id).catchError((Object _) {});
          await xmpp.removeBookmark(id).catchError((Object _) {});
        }
        for (final account in [a, b]) {
          await account.close();
          if (account.container.read(accountControllerProvider)
              is AccountSignedIn) {
            await account.controller.signOut();
          }
        }
      });

      await a.signIn();
      await b.signIn();
      await a.waitOnline();
      await b.waitOnline();

      room = await a.chats.createGroup('Encrypted group', [b.jid]);
      final id = room;
      // B is not A's contact: the invitation waits for B.
      await _until(
        () async => (await b.chats.watchGroupInvites().first).any(
          (i) => i.room == id && i.from == a.jid,
        ),
        'B to get the invitation',
      );
      await b.chats.acceptGroupInvite(id);
      await _until(
        () async => (await b.chats.watchGroup(id).first)?.joined ?? false,
        'B in the room',
      );
      await _until(
        () async => (await a.chats.watchGroup(id).first)!.members.any(
          (m) => m.jid == b.jid,
        ),
        'B in A\'s member list',
      );

      final secret = 'group secret ${Random.secure().nextInt(1 << 30)}';
      await a.chats.sendText(id, secret);
      await _until(
        () async =>
            (await b.messages(id))
                .any((m) => m.text == secret && m.senderJid == a.jid),
        'B to decrypt the group message',
      );
      final sent = (await a.messages(id)).firstWhere((m) => m.text == secret);
      await b.chats.toggleReaction(id, sent.id, '👍');
      await _until(
        () async =>
            (await a.messages(id))
                .firstWhere((m) => m.id == sent.id)
                .reactions[b.jid] !=
            null,
        'A to see B\'s reaction',
      );
      await a.chats.editMessage(id, sent.id, '$secret (edited)');
      await _until(
        () async =>
            (await b.messages(id)).any((m) => m.id == sent.id && m.edited),
        'B to see the edit',
      );

      // On the wire: one envelope to the room, never the text; no receipts.
      final groupPayloads = b.events.where(
        (e) => e.groupchat && e.kind == XmppEventKind.payload,
      );
      expect(groupPayloads, isNotEmpty);
      for (final e in [...a.events, ...b.events]) {
        expect(e.text ?? '', isNot(contains(secret)));
        if (e.groupchat) expect(e.kind, isNot(XmppEventKind.message));
      }
      expect(
        (await a.messages(id)).firstWhere((m) => m.id == sent.id).status,
        isNot(MessageStatus.delivered),
      );
      for (final line in [...a.log, ...b.log]) {
        expect(line, isNot(contains(secret)));
      }

      await b.chats.leaveGroup(id);
      await _until(
        () async => !(await a.chats.watchGroup(id).first)!.members.any(
          (m) => m.jid == b.jid,
        ),
        'B gone from A\'s member list',
      );
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
