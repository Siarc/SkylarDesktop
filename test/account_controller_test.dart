import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:skylar_desktop/features/account/application/account_controller.dart';
import 'package:skylar_desktop/features/account/data/phone_number.dart';
import 'package:skylar_desktop/features/calls/application/call_controller.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_controller.dart';

import 'support/account_fakes.dart';

void main() {
  late AccountTestRig rig;
  late ProviderContainer container;

  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 20));

  Future<void> start({AccountSession? saved}) async {
    rig = AccountTestRig(saved: saved);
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

      // The newest blob is kept; the ones it replaced are wiped.
      final made = rig.keys.made;
      expect(made, hasLength(3));
      expect(signedIn.session.deviceKeys, same(made.last));
      expect(made[0], everyElement(0));
      expect(made[1], everyElement(0));
      expect(rig.store.session!.sessionToken, 'session-1');
      expect(rig.store.session!.deviceKeys, same(made.last));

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
    for (final blob in rig.keys.made) {
      expect(blob, everyElement(0));
    }
  });

  test('restores a saved session without a code and connects', () async {
    await start(saved: savedSession());
    expect(state(), isA<AccountSignedIn>());
    await settle();
    expect(rig.api.calls, isNot(contains(startsWith('verify'))));
    expect(rig.clients.single.config.token, 'xmpp-token-1');
    expect(xmpp(), isA<XmppOnline>());
    expect(rig.api.calls, contains('devices'));
    expect((state() as AccountSignedIn).devices, hasLength(2));
  });

  test('an expired saved session is dropped', () async {
    final saved = savedSession(
      sessionExpiresAt: DateTime.now().toUtc().subtract(
        const Duration(minutes: 1),
      ),
    );
    await start(saved: saved);
    expect(state(), isA<AccountSignedOut>());
    expect((state() as AccountSignedOut).error, isA<SessionEndedException>());
    expect(rig.store.session, isNull);
    expect(saved.deviceKeys, everyElement(0));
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
    final saved = savedSession();
    await start(saved: saved);
    await settle();
    await account().removeDevice(testDeviceId);
    expect(rig.api.calls, contains('remove $testDeviceId'));
    expect(state(), isA<AccountSignedOut>());
    expect((state() as AccountSignedOut).error, isNull);
    expect(rig.store.session, isNull);
    expect(saved.deviceKeys, everyElement(0));
    expect(xmpp(), isA<XmppOffline>());
    // The device id survives sign-out.
    expect(await rig.store.deviceId(), testDeviceId);
  });

  test('republishes the bundle when maintenance rotates it', () async {
    rig = AccountTestRig(saved: savedSession());
    rig.keys.bundleChangesOnMaintain = true;
    container = ProviderContainer(overrides: rig.overrides);
    addTearDown(container.dispose);
    container.listen(accountControllerProvider, (_, _) {});
    container.listen(xmppControllerProvider, (_, _) {});
    await settle();
    expect(rig.api.directory.calls, ['bundle $testJid/$testDeviceId']);
    expect(rig.store.session!.deviceKeys, same(rig.keys.made.single));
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
