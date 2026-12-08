// Contacts between two phone-signed-in accounts over the real dev server:
// A adds B by phone number (POST /v2/contacts/lookup, then roster add and
// subscribe), B accepts, both see each other online with names, A sets a
// profile name and B sees it, A blocks and unblocks B, then both sign out.
//
//   flutter test integration_test/contacts_test.dart -d macos \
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
import 'package:skylar_desktop/features/contacts/application/contacts_controller.dart';
import 'package:skylar_desktop/features/e2ee/data/e2ee_store.dart';
import 'package:skylar_desktop/features/xmpp/outbox_store.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_controller.dart';
import 'package:skylar_desktop/src/rust/frb_generated.dart';

String _randomTestNumber() {
  final r = Random.secure();
  return '+88019${List.generate(8, (_) => r.nextInt(10)).join()}';
}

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
    container.listen(contactsControllerProvider, (_, _) {});
  }

  final ProviderContainer container;

  AccountController get controller =>
      container.read(accountControllerProvider.notifier);
  AccountSignedIn get signedIn =>
      container.read(accountControllerProvider) as AccountSignedIn;
  String get jid => signedIn.jid;
  String get phone => signedIn.phone;

  ContactsController get contacts =>
      container.read(contactsControllerProvider.notifier);
  ContactsState get state => container.read(contactsControllerProvider);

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

  Future<void> waitReady() async {
    await _until(
      () => container.read(xmppControllerProvider) is XmppOnline,
      'XMPP online',
      timeout: const Duration(seconds: 20),
    );
    await _until(() => state.enabled && state.loaded, 'the roster');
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
    'add by phone, accept, presence, profile name, block and unblock',
    () async {
      final a = _Account();
      final b = _Account();
      addTearDown(a.container.dispose);
      addTearDown(b.container.dispose);
      addTearDown(() async {
        // Remove the test devices even when the test failed.
        for (final account in [a, b]) {
          if (account.container.read(accountControllerProvider)
              is AccountSignedIn) {
            await account.controller.signOut();
          }
        }
      });

      await a.signIn();
      await b.signIn();
      await a.waitReady();
      await b.waitReady();
      final aJid = a.jid, bJid = b.jid;

      // --- A adds B by phone number -----------------------------------------
      expect(
        await a.contacts.addByPhone('+14155550000'),
        isA<ContactNotOnSkylar>(),
        reason: 'a number without an account',
      );
      final added = await a.contacts.addByPhone(b.phone);
      expect(added, isA<ContactAdded>());
      expect((added as ContactAdded).jid, bJid);
      await _until(() => a.state.roster.containsKey(bJid), 'B in A\'s roster');
      expect(a.state.viewOf(bJid).waiting, isTrue);

      // --- B sees the request and accepts -----------------------------------
      await _until(
        () => b.state.requests.any((r) => r.jid == aJid),
        'the request at B',
      );
      b.contacts.accept(aJid);

      // Both directions: A's auto-approval of B's request back.
      await _until(
        () =>
            (a.state.roster[bJid]?.subscription == 'both') &&
            (b.state.roster[aJid]?.subscription == 'both'),
        'mutual subscription',
      );
      await _until(
        () => a.state.isOnline(bJid) && b.state.isOnline(aJid),
        'each other online',
      );
      expect(a.state.viewOf(bJid).name, b.phone);
      expect(b.state.viewOf(aJid).name, a.phone);
      expect(a.state.requests, isEmpty);
      expect(b.state.requests, isEmpty);

      // --- A sets a profile name; B sees it ---------------------------------
      final name = 'Tester ${Random.secure().nextInt(1 << 20)}';
      await a.contacts.saveOwnProfile(name: name);
      await _until(
        () => b.state.viewOf(aJid).name == name,
        'B to see A\'s new name',
      );

      // --- A blocks and unblocks B ------------------------------------------
      await a.contacts.block(bJid);
      expect(a.state.isBlocked(bJid), isTrue);
      await _until(() => !b.state.isOnline(aJid), 'A offline to B (blocked)');
      await a.contacts.unblock(bJid);
      expect(a.state.isBlocked(bJid), isFalse);
      await _until(
        () => b.state.isOnline(aJid),
        'A online to B again',
        timeout: const Duration(seconds: 30),
      );

      // --- sign both out ----------------------------------------------------
      for (final account in [a, b]) {
        await account.controller.signOut();
        expect(
          account.container.read(accountControllerProvider),
          isA<AccountSignedOut>(),
        );
        expect(account.state.enabled, isFalse);
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
