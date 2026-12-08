import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:skylar_desktop/features/account/application/account_controller.dart';
import 'package:skylar_desktop/features/account/data/phone_number.dart';
import 'package:skylar_desktop/features/calls/application/call_controller.dart';
import 'package:skylar_desktop/features/e2ee/data/device_keys.dart';
import 'package:skylar_desktop/features/e2ee/data/e2ee_store.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_controller.dart';

import 'support/account_fakes.dart';

void main() {
  late AccountTestRig rig;
  late ProviderContainer container;

  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 20));

  /// Starts the app. [keys] are stored in the E2ee store first (an earlier
  /// sign-in); [prepare] adjusts the rig before the controller starts.
  Future<void> start({
    AccountSession? saved,
    Uint8List? keys,
    MemoryE2eeStore? e2eeStore,
    void Function(AccountTestRig rig)? prepare,
  }) async {
    rig = AccountTestRig(saved: saved, e2eeStore: e2eeStore);
    if (keys != null) await rig.storeKeys(keys);
    prepare?.call(rig);
    container = ProviderContainer(overrides: rig.overrides);
    addTearDown(container.dispose);
    container.listen(accountControllerProvider, (_, _) {});
    container.listen(xmppControllerProvider, (_, _) {});
    await settle();
  }

  AccountState state() => container.read(accountControllerProvider);
  AccountController account() =>
      container.read(accountControllerProvider.notifier);
  XmppState xmpp() => container.read(xmppControllerProvider);

  group('toE164', () {
    test('joins the country code and drops a trunk 0', () {
      expect(
        toE164(countryCode: '+880', number: '01712-345678'),
        '+8801712345678',
      );
      expect(
        toE164(countryCode: '880', number: '1712 345678'),
        '+8801712345678',
      );
      expect(
        toE164(countryCode: '+880', number: '+44 20 7946 0958'),
        '+442079460958',
      );
      expect(
        toE164(countryCode: '+1', number: '0044 20 7946 0958'),
        '+442079460958',
      );
    });

    test('refuses what cannot be a number', () {
      expect(toE164(countryCode: '+880', number: ''), isNull);
      expect(toE164(countryCode: '+880', number: '12'), isNull);
      expect(toE164(countryCode: '+880', number: 'abc12345678'), isNull);
      expect(toE164(countryCode: '+880', number: '1' * 16), isNull);
    });
  });

  test('without a saved session it is signed out', () async {
    await start();
    expect(state(), isA<AccountSignedOut>());
  });

  test(
    'signs in: keys published, session saved, XMPP online as the device',
    () async {
      await start();
      await account().requestCode(testPhone);
      expect(state(), isA<AccountCodeSent>());
      expect((state() as AccountCodeSent).phone, testPhone);

      await account().verifyCode('123456');
      expect(rig.api.calls, contains('verify $testPhone 123456 $testDeviceId'));

      // Stale entries cleared, bundle, then one batch of 100 of each kind.
      expect(rig.api.directory.calls, [
        'delete $testJid/$testDeviceId',
        'bundle $testJid/$testDeviceId',
        'batch $testJid/$testDeviceId x25519 100',
        'batch $testJid/$testDeviceId ml-kem-768 100',
      ]);

      final signedIn = state() as AccountSignedIn;
      expect(
        signedIn.reviewingDevices,
        isTrue,
        reason: 'another device exists',
      );
      expect(signedIn.otherDevices.single.deviceId, 'android-1');

      // The E2ee store holds the newest blob; the ones it replaced are
      // wiped, and the session store never sees a key.
      final made = rig.keys.made;
      expect(made, hasLength(3));
      expect(await rig.storedKeys(), made.last);
      expect(made[0], everyElement(0));
      expect(made[1], everyElement(0));
      expect(rig.store.session!.sessionToken, 'session-1');
      expect(rig.store.session!.legacyDeviceKeys, isNull);
      expect(rig.store.session!.toJson(), isNot(contains('deviceKeys')));

      // One service for the account, as this device.
      final e2ee = container.read(e2eeServiceProvider)!;
      expect(e2ee.ownUser, testJid);
      expect(e2ee.ownDevice, testDeviceId);
      expect(await e2ee.hasDeviceKeys, isTrue);

      await settle();
      final config = rig.clients.single.config;
      expect(config.jid, testJid);
      expect(config.token, 'xmpp-token-1');
      expect(config.resource, testDeviceId);
      expect(xmpp(), isA<XmppOnline>());

      account().finishDeviceReview();
      expect((state() as AccountSignedIn).reviewingDevices, isFalse);
    },
  );

  test('skips the devices review when there are no other devices', () async {
    await start();
    rig.api.devicesList = [device(testDeviceId, current: true)];
    await account().requestCode(testPhone);
    await account().verifyCode('123456');
    expect((state() as AccountSignedIn).reviewingDevices, isFalse);
  });

  test('a wrong code keeps the code screen', () async {
    await start();
    await account().requestCode(testPhone);
    rig.api.verifyError = const WrongCodeException(
      message: 'x',
      attemptsLeft: 2,
    );
    await expectLater(
      account().verifyCode('000000'),
      throwsA(isA<WrongCodeException>()),
    );
    expect(state(), isA<AccountCodeSent>());
  });

  test('account_exists keeps the code screen and creates nothing', () async {
    await start();
    await account().requestCode(testPhone);
    rig.api.verifyError = const AccountExistsException(message: 'taken');
    await expectLater(
      account().verifyCode('123456'),
      throwsA(isA<AccountExistsException>()),
    );
    expect(state(), isA<AccountCodeSent>());
    expect(rig.keys.made, isEmpty);
    expect(rig.store.session, isNull);
  });

  test('a failed key upload removes the half set-up device', () async {
    await start();
    await account().requestCode(testPhone);
    rig.api.directory.failUploads = const ServerRequestException(
      status: 400,
      code: 'bad_size',
      message: 'x',
    );
    await expectLater(
      account().verifyCode('123456'),
      throwsA(isA<ServerRequestException>()),
    );
    expect(state(), isA<AccountSignedOut>());
    expect((state() as AccountSignedOut).error, isA<ServerRequestException>());
    expect(rig.api.calls, contains('remove $testDeviceId'));
    expect(rig.store.session, isNull);
    expect(await rig.e2eeStore.load(testJid, testDeviceId), isNull);
    expect(container.read(e2eeServiceProvider), isNull);
    for (final blob in rig.keys.made) {
      expect(blob, everyElement(0));
    }
  });

  test('restores a saved session without a code and connects', () async {
    await start(saved: savedSession(), keys: Uint8List.fromList([7, 7, 7]));
    expect(state(), isA<AccountSignedIn>());
    await settle();
    expect(rig.api.calls, isNot(contains(startsWith('verify'))));
    expect(rig.clients.single.config.token, 'xmpp-token-1');
    expect(xmpp(), isA<XmppOnline>());
    expect(rig.api.calls, contains('devices'));
    expect((state() as AccountSignedIn).devices, hasLength(2));
    // The stored keys are used as they are: nothing created or uploaded.
    expect(rig.keys.creates, 0);
    expect(rig.api.directory.calls, isEmpty);
    expect(rig.api.directory.statusChecks, 1);
    expect(container.read(e2eeServiceProvider)!.ownUser, testJid);
  });

  test('an expired saved session is dropped', () async {
    final saved = savedSession(
      sessionExpiresAt: DateTime.now().toUtc().subtract(
        const Duration(minutes: 1),
      ),
    );
    await start(saved: saved, keys: Uint8List.fromList([7, 7, 7]));
    expect(state(), isA<AccountSignedOut>());
    expect((state() as AccountSignedOut).error, isA<SessionEndedException>());
    expect(rig.store.session, isNull);
    expect(await rig.e2eeStore.load(testJid, testDeviceId), isNull);
  });

  test('refreshes the XMPP token when it expires within a day', () async {
    await start(
      saved: savedSession(
        xmpp: xmppLogin(
          expiresAt: DateTime.now().toUtc().add(const Duration(hours: 5)),
        ),
      ),
    );
    await settle();
    expect(rig.api.calls.first, 'xmpp-token');
    expect(rig.clients.single.config.token, 'xmpp-token-2');
    expect(rig.store.session!.xmpp.token, 'xmpp-token-2');
  });

  test(
    'refreshes the XMPP token and retries when sign-in fails at start',
    () async {
      rig = AccountTestRig(saved: savedSession());
      rig.rejectedTokens.add('xmpp-token-1');
      container = ProviderContainer(overrides: rig.overrides);
      addTearDown(container.dispose);
      container.listen(accountControllerProvider, (_, _) {});
      container.listen(xmppControllerProvider, (_, _) {});
      await settle();
      await settle();
      expect(rig.clients.map((c) => c.config.token), [
        'xmpp-token-1',
        'xmpp-token-2',
      ]);
      expect(xmpp(), isA<XmppOnline>());
    },
  );

  test('a refused session token signs out', () async {
    await start(saved: savedSession());
    await settle();
    rig.api.revoked.add('session-1');
    await expectLater(
      account().refreshDevices(),
      throwsA(isA<SessionEndedException>()),
    );
    expect(state(), isA<AccountSignedOut>());
    expect((state() as AccountSignedOut).error, isA<SessionEndedException>());
    expect(rig.store.session, isNull);
    expect(xmpp(), isA<XmppOffline>());
  });

  test('removes another device', () async {
    await start(saved: savedSession());
    await settle();
    await account().removeDevice('android-1');
    expect(rig.api.calls, contains('remove android-1'));
    expect((state() as AccountSignedIn).devices!.map((d) => d.deviceId), [
      testDeviceId,
    ]);
  });

  test('removing this device signs out and wipes the keys', () async {
    final keys = Uint8List.fromList([7, 7, 7]);
    await start(saved: savedSession(), keys: keys);
    await settle();
    final held = (await rig.e2eeStore.load(testJid, testDeviceId))!;
    expect(held.deviceKeys, [7, 7, 7]);
    await account().removeDevice(testDeviceId);
    expect(rig.api.calls, contains('remove $testDeviceId'));
    expect(state(), isA<AccountSignedOut>());
    expect((state() as AccountSignedOut).error, isNull);
    expect(rig.store.session, isNull);
    // The E2ee store is cleared and the service's keys wiped.
    expect(await rig.e2eeStore.load(testJid, testDeviceId), isNull);
    expect(container.read(e2eeServiceProvider), isNull);
    expect(xmpp(), isA<XmppOffline>());
    // The device id survives sign-out.
    expect(await rig.store.deviceId(), testDeviceId);
  });

  test('republishes the bundle when maintenance rotates it', () async {
    final old = Uint8List.fromList([7, 7, 7]);
    await start(
      saved: savedSession(),
      keys: old,
      prepare: (rig) => rig.keys.bundleChangesOnMaintain = true,
    );
    await settle();
    expect(rig.api.directory.calls, ['bundle $testJid/$testDeviceId']);
    expect(await rig.storedKeys(), rig.keys.made.single);
  });

  group('the E2ee store owns the device keys', () {
    test('keys are created once, and a restart reuses them', () async {
      final e2eeStore = MemoryE2eeStore();
      await start(e2eeStore: e2eeStore);
      await account().requestCode(testPhone);
      await account().verifyCode('123456');
      await settle();
      expect(rig.keys.creates, 1);
      final blob = await rig.storedKeys();
      final session = rig.store.session!;
      container.dispose();

      // Restart with the same stores.
      await start(saved: session, e2eeStore: e2eeStore);
      await settle();
      expect(state(), isA<AccountSignedIn>());
      expect(rig.keys.creates, 0);
      expect(rig.api.directory.calls, isEmpty);
      expect(await rig.storedKeys(), blob);
    });

    test('a session file blob moves into the E2ee store once', () async {
      await start(
        saved: savedSession(legacyDeviceKeys: Uint8List.fromList([5, 5, 5])),
      );
      await settle();
      expect(state(), isA<AccountSignedIn>());
      expect(await rig.storedKeys(), [5, 5, 5]);
      expect(rig.store.session!.legacyDeviceKeys, isNull);
      expect(rig.store.session!.toJson(), isNot(contains('deviceKeys')));
      expect(rig.keys.creates, 0);
      expect(rig.api.directory.calls, isEmpty);
    });

    test('keys already in the E2ee store win over the session file', () async {
      final legacy = Uint8List.fromList([5, 5, 5]);
      await start(
        saved: savedSession(legacyDeviceKeys: legacy),
        keys: Uint8List.fromList([7, 7, 7]),
      );
      await settle();
      expect(await rig.storedKeys(), [7, 7, 7]);
      expect(legacy, everyElement(0));
      expect(rig.store.session!.legacyDeviceKeys, isNull);
    });

    test('a device whose keys were lost publishes new ones', () async {
      await start(saved: savedSession());
      await settle();
      expect(state(), isA<AccountSignedIn>());
      expect(rig.keys.creates, 1);
      expect(rig.api.directory.calls, [
        'delete $testJid/$testDeviceId',
        'bundle $testJid/$testDeviceId',
        'batch $testJid/$testDeviceId x25519 100',
        'batch $testJid/$testDeviceId ml-kem-768 100',
      ]);
      expect(await rig.storedKeys(), rig.keys.made.last);
    });

    test('start-up refills a pool that runs low', () async {
      await start(
        saved: savedSession(),
        keys: Uint8List.fromList([7, 7, 7]),
        prepare: (rig) => rig.api.directory.remaining = const KeyPoolRemaining(
          x25519: 19,
          mlKem768: 20,
        ),
      );
      await settle();
      expect(rig.api.directory.calls, [
        'batch $testJid/$testDeviceId x25519 100',
      ]);
      expect(rig.api.directory.batches.single.kind, OneTimeKeyKind.x25519);
      expect(await rig.storedKeys(), rig.keys.made.single);
    });
  });

  test(
    'calls get their LiveKit token from the server when signed in',
    () async {
      await start(saved: savedSession());
      final source = container.read(callJoinPassProvider)!;
      final pass = await source(room: 'room-1', account: testJid);
      expect(pass.url, 'ws://lk');
      expect(pass.identity, startsWith('$testJid#'));
    },
  );
}
