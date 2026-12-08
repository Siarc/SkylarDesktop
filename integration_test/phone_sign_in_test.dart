// Phone sign-in against the real Skylar server, ejabberd and the Rust core:
// a fresh random test number signs in with the dev server's fixed code,
// publishes its keys, goes online on XMPP as this device, then signs out.
//
//   flutter test integration_test/phone_sign_in_test.dart -d macos \
//     --dart-define-from-file=config/dev.json
//
// Needs SKYLAR_SERVER_URL, SKYLAR_SERVER_READ_TOKEN, SKYLAR_DEV_OTP_CODE and
// SKYLAR_XMPP_HOST; skips itself without them. Each run creates a new
// account (+88019 and 8 random digits) on the dev server.
import 'dart:io';
import 'dart:math';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:skylar_desktop/core/config/dev_config.dart';
import 'package:skylar_desktop/features/account/application/account_controller.dart';
import 'package:path_provider/path_provider.dart';
import 'package:skylar_desktop/features/account/data/session_store.dart';
import 'package:skylar_desktop/features/account/data/session_store_io.dart';
import 'package:skylar_desktop/features/e2ee/data/e2ee_store.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_controller.dart';
import 'package:skylar_desktop/src/rust/frb_generated.dart';

String _randomTestNumber() {
  final r = Random.secure();
  return '+88019${List.generate(8, (_) => r.nextInt(10)).join()}';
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
    'signs in by phone, publishes keys, goes online, signs out',
    () async {
      // Never touch the developer's own saved session or keys.
      final store = MemorySessionStore();
      final e2eeStore = MemoryE2eeStore();
      final container = ProviderContainer(
        overrides: [
          sessionStoreProvider.overrideWithValue(store),
          e2eeStoreProvider.overrideWithValue(e2eeStore),
        ],
      );
      addTearDown(container.dispose);
      container.listen(accountControllerProvider, (_, _) {});
      container.listen(xmppControllerProvider, (_, _) {});
      final account = container.read(accountControllerProvider.notifier);
      final api = container.read(accountApiProvider)!;

      // Restoring finds nothing.
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(
        container.read(accountControllerProvider),
        isA<AccountSignedOut>(),
      );

      // --- sign in (a taken number gets 409 account_exists: try another) --
      String? phone;
      for (var attempt = 0; attempt < 3 && phone == null; attempt++) {
        final candidate = _randomTestNumber();
        await account.requestCode(candidate);
        try {
          await account.verifyCode(DevConfig.devOtpCode!);
          phone = candidate;
        } on AccountExistsException {
          account.changeNumber();
        }
      }
      expect(phone, isNotNull, reason: 'three random numbers were taken');

      final signedIn = container.read(accountControllerProvider);
      expect(signedIn, isA<AccountSignedIn>());
      final session = (signedIn as AccountSignedIn).session;
      final deviceId = session.deviceId;
      expect(deviceId, matches(RegExp(r'^desktop-[0-9a-f]{12}$')));
      expect(session.phone, phone);
      expect(
        session.jid,
        '${phone!.substring(1)}@${session.jid.split('@')[1]}',
      );
      expect(session.xmpp.resource, deviceId);
      expect(store.session?.sessionToken, session.sessionToken);

      // --- the device is in the account's list ---------------------------
      final devices = await account.refreshDevices();
      final self = devices.singleWhere((d) => d.deviceId == deviceId);
      expect(self.current, isTrue);
      expect(self.platform, 'macos');
      expect(self.appVersion, isNotEmpty);

      // --- keys were published -------------------------------------------
      final directory = container.read(keyDirectoryProvider)!;
      expect(await directory.deviceIds(session.jid), contains(deviceId));
      final fetched = await directory.fetchBundle(
        user: session.jid,
        deviceId: deviceId,
        claim: false,
      );
      final e2ee = container.read(e2eeServiceProvider)!;
      expect(e2ee.ownUser, session.jid);
      expect(e2ee.ownDevice, deviceId);
      final own = await e2ee.deviceBundle();
      expect(fetched.bundle, own.bundle);
      // The keys live only in the E2ee store, never in the session.
      expect(store.session?.legacyDeviceKeys, isNull);
      expect(await e2eeStore.load(session.jid, deviceId), isNotNull);
      expect(fetched.oneTimeX25519, isNull, reason: 'claim=0 takes nothing');
      expect(fetched.remaining.x25519, 100);
      expect(fetched.remaining.mlKem768, 100);

      // --- XMPP online with the device token, resource = device id -------
      final end = DateTime.now().add(const Duration(seconds: 20));
      while (container.read(xmppControllerProvider) is! XmppOnline) {
        final s = container.read(xmppControllerProvider);
        if (s is XmppFailed) fail('XMPP sign-in failed: ${s.message}');
        if (DateTime.now().isAfter(end)) fail('XMPP did not come online');
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      final online = container.read(xmppControllerProvider) as XmppOnline;
      expect(online.boundJid, '${session.jid}/$deviceId');
      expect(
        await container.read(xmppControllerProvider.notifier).ping(),
        lessThan(2000),
      );

      // --- calls get a server-issued LiveKit token -----------------------
      final call = await account.callToken('phone-sign-in-test');
      expect(call.identity, startsWith('${session.jid}#'));
      expect(call.url, startsWith('ws'));

      // --- sign out: this device is removed, its token refused -----------
      final token = session.sessionToken;
      await account.signOut();
      expect(
        container.read(accountControllerProvider),
        isA<AccountSignedOut>(),
      );
      expect(container.read(xmppControllerProvider), isA<XmppOffline>());
      expect(store.session, isNull);
      expect(await e2eeStore.load(session.jid, deviceId), isNull);
      expect(container.read(e2eeServiceProvider), isNull);
      await expectLater(
        api.devices(token),
        throwsA(isA<UnauthorizedException>()),
      );
      await expectLater(
        api
            .keyDirectory('')
            .fetchBundle(user: session.jid, deviceId: deviceId, claim: false),
        throwsA(
          isA<ServerRequestException>().having((e) => e.status, 'status', 404),
        ),
        reason: 'the bundle was deleted with the device',
      );
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test('the debug session file works in the app sandbox', () async {
    // A subfolder, so the developer's own dev_account.json is untouched.
    final support = await getApplicationSupportDirectory();
    final dir = Directory('${support.path}/integration_test_session');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final store = FileSessionStore(directory: () async => dir);
    final id = await store.deviceId();
    expect(id, matches(RegExp(r'^desktop-[0-9a-f]{12}$')));
    final session = AccountSession(
      deviceId: id,
      sessionToken: 'test-token',
      sessionExpiresAt: DateTime.utc(2030),
      jid: 'test@localhost',
      phone: '+8801900000000',
      xmpp: XmppLogin(
        jid: 'test@localhost',
        token: 'x',
        expiresAt: DateTime.utc(2030),
        resource: id,
      ),
    );
    await store.save(session);

    // A new store (as after a restart) reads it back.
    final again = FileSessionStore(directory: () async => dir);
    expect(await again.deviceId(), id);
    final loaded = await again.load();
    expect(loaded?.sessionToken, 'test-token');
    expect(loaded?.legacyDeviceKeys, isNull, reason: 'keys are never saved');
    await again.clear();
    expect(await FileSessionStore(directory: () async => dir).load(), isNull);
    expect(await FileSessionStore(directory: () async => dir).deviceId(), id);
  });
}
