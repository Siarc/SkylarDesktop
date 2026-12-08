// End-to-end encryption through the real Skylar key directory and the Rust
// core, without XMPP: two fresh phone accounts (each with its own stores)
// sign in, A encrypts for B with B's bundle and claimed one-time keys from
// the server, B decrypts the envelope bytes, replies, and A decrypts.
//
//   flutter test integration_test/e2ee_keydir_test.dart -d macos \
//     --dart-define-from-file=config/dev.json
//
// Needs SKYLAR_SERVER_URL, SKYLAR_SERVER_READ_TOKEN and SKYLAR_DEV_OTP_CODE;
// skips itself without them. Each run creates two accounts (+88019 and 8
// random digits) on the dev server and removes their devices at the end.
import 'dart:math';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:skylar_desktop/core/config/dev_config.dart';
import 'package:skylar_desktop/features/account/application/account_controller.dart';
import 'package:skylar_desktop/features/account/data/session_store.dart';
import 'package:skylar_desktop/features/e2ee/application/e2ee_service.dart';
import 'package:skylar_desktop/features/e2ee/data/e2ee_store.dart';
import 'package:skylar_desktop/features/e2ee/domain/e2ee_content.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_controller.dart';
import 'package:skylar_desktop/src/rust/frb_generated.dart';

String _randomTestNumber() {
  final r = Random.secure();
  return '+88019${List.generate(8, (_) => r.nextInt(10)).join()}';
}

/// One signed-in test account with its own session and E2ee stores.
class _Account {
  _Account()
    : container = ProviderContainer(
        overrides: [
          sessionStoreProvider.overrideWithValue(MemorySessionStore()),
          e2eeStoreProvider.overrideWithValue(MemoryE2eeStore()),
          // No XMPP: envelopes are handed over directly.
          xmppServerProvider.overrideWithValue(null),
        ],
      ) {
    container.listen(accountControllerProvider, (_, _) {});
    container.listen(e2eeServiceProvider, (_, _) {});
  }

  final ProviderContainer container;

  AccountController get controller =>
      container.read(accountControllerProvider.notifier);
  AccountSignedIn get signedIn =>
      container.read(accountControllerProvider) as AccountSignedIn;
  E2eeService get e2ee => container.read(e2eeServiceProvider)!;
  KeyDirectory get directory => container.read(keyDirectoryProvider)!;

  Future<KeyPoolRemaining> pool() =>
      directory.ownStatus(user: signedIn.jid, deviceId: signedIn.deviceId);

  /// Signs in with a fresh random number (another one if it is taken).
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
}

int _id = 0;

TextContent _text(String body) => TextContent(
  id: 'e2ee-keydir-${_id++}',
  sentAt: DateTime.now().toUtc(),
  body: body,
);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => RustLib.init());

  final skip = !DevConfig.serverConfigured || DevConfig.devOtpCode == null
      ? 'needs SKYLAR_SERVER_URL, SKYLAR_SERVER_READ_TOKEN and '
            'SKYLAR_DEV_OTP_CODE'
      : false;

  test(
    'two accounts exchange envelopes with keys from the key directory',
    () async {
      final a = _Account();
      final b = _Account();
      addTearDown(a.container.dispose);
      addTearDown(b.container.dispose);
      final signedOut = <_Account>{};
      addTearDown(() async {
        // Remove the test devices even when the test failed.
        for (final account in [a, b]) {
          if (signedOut.contains(account)) continue;
          if (account.container.read(accountControllerProvider)
              is AccountSignedIn) {
            await account.controller.signOut();
          }
        }
      });

      await a.signIn();
      await b.signIn();
      final aJid = a.signedIn.jid;
      final bJid = b.signedIn.jid;
      expect(aJid, isNot(bJid));
      expect(a.e2ee.ownUser, aJid);
      expect(a.e2ee.ownDevice, a.signedIn.deviceId);
      expect(b.e2ee.ownUser, bJid);

      final bBefore = await b.pool();
      expect(bBefore.x25519, 100);
      expect(bBefore.mlKem768, 100);

      // --- A -> B: a new session from B's bundle and one-time keys -------
      final first = await a.e2ee.encryptForUser(bJid, _text('hello B'));
      expect(first.to, bJid);
      expect(first.recipients.map((d) => '${d.user}/${d.device}'), [
        '$bJid/${b.signedIn.deviceId}',
      ]);
      expect(first.unavailable, isEmpty);

      final bAfter = await b.pool();
      expect(bAfter.x25519, bBefore.x25519 - 1, reason: 'one claimed');
      expect(bAfter.mlKem768, bBefore.mlKem768 - 1, reason: 'one claimed');

      final atB = await b.e2ee.decrypt(first.envelope, from: aJid);
      expect((atB.content as TextContent).body, 'hello B');
      expect(atB.sender.user, aJid);
      expect(atB.sender.device, a.signedIn.deviceId);
      expect(atB.chatJid, aJid);
      expect(atB.newSession, isTrue);
      expect(atB.outgoing, isFalse);

      // --- B -> A: the reply ---------------------------------------------
      final aBefore = await a.pool();
      final reply = await b.e2ee.encryptForUser(
        aJid,
        TextContent(
          id: 'e2ee-keydir-reply',
          sentAt: DateTime.now().toUtc(),
          body: 'hello A',
          replyTo: atB.content.id,
        ),
      );
      final atA = await a.e2ee.decrypt(reply.envelope, from: '$bJid/x');
      expect((atA.content as TextContent).body, 'hello A');
      expect((atA.content as TextContent).replyTo, atB.content.id);
      expect(atA.chatJid, bJid);
      // B already had a session with A's device (from A's message), so the
      // reply consumed none of A's one-time keys.
      expect((await a.pool()).x25519, aBefore.x25519);

      // --- and once more, inside the session -----------------------------
      final again = await a.e2ee.encryptForUser(bJid, _text('again'));
      expect(
        ((await b.e2ee.decrypt(again.envelope)).content as TextContent).body,
        'again',
      );
      expect((await b.pool()).x25519, bAfter.x25519, reason: 'no new claim');

      // --- sign both out: devices removed, keys gone ---------------------
      final api = a.container.read(accountApiProvider)!;
      final devices = [
        (aJid, a.signedIn.deviceId),
        (bJid, b.signedIn.deviceId),
      ];
      for (final account in [a, b]) {
        await account.controller.signOut();
        signedOut.add(account);
        expect(account.container.read(e2eeServiceProvider), isNull);
      }
      for (final (user, device) in devices) {
        await expectLater(
          api
              .keyDirectory('')
              .fetchBundle(user: user, deviceId: device, claim: false),
          throwsA(
            isA<ServerRequestException>().having(
              (e) => e.status,
              'status',
              404,
            ),
          ),
        );
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
