import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:skylar_desktop/app.dart';
import 'package:skylar_desktop/core/settings/settings_controller.dart';
import 'package:skylar_desktop/features/account/application/account_controller.dart';
import 'package:skylar_desktop/features/account/presentation/phone_sign_in_card.dart';
import 'package:skylar_desktop/features/linking/application/linking_controller.dart';
import 'package:skylar_desktop/features/linking/data/linking_service.dart';

import 'support/account_fakes.dart';

void main() {
  late AccountTestRig rig;
  late FakeLinkingService linking;
  late ProviderContainer container;

  Future<void> pumpApp(
    WidgetTester tester, {
    AccountSession? saved,
    Locale? locale,
    void Function(AccountTestRig rig)? setUp,
  }) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    rig = AccountTestRig(saved: saved);
    // A saved session comes with the keys its sign-in stored.
    if (saved != null) await rig.storeKeys(Uint8List.fromList([7, 7, 7]));
    setUp?.call(rig);
    linking = FakeLinkingService(approvalDelay: Duration.zero);
    container = ProviderContainer(
      overrides: [
        ...rig.overrides,
        linkingServiceProvider.overrideWithValue(linking),
      ],
    );
    if (locale != null) {
      container.read(settingsProvider.notifier).setLocale(locale);
    }
    await tester.pumpWidget(
      UncontrolledProviderScope(container: container, child: const SkylarApp()),
    );
    await tester.pumpAndSettle();
  }

  Future<void> shutdown(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    linking.dispose();
    container.dispose();
  }

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.pumpAndSettle();
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  Future<void> enterNumber(WidgetTester tester) async {
    await tester.enterText(
      find.byKey(PhoneSignInCard.numberFieldKey),
      '01712-345678',
    );
    await tap(tester, find.widgetWithText(FilledButton, 'Send code'));
  }

  testWidgets('phone, code, devices review, then the chats', (tester) async {
    await pumpApp(tester);
    expect(find.text('Sign in with your phone number'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(PhoneSignInCard.countryCodeFieldKey),
        matching: find.text('+880'),
      ),
      findsOneWidget,
    );

    await enterNumber(tester);
    expect(rig.api.calls, ['request $testPhone']);
    expect(find.text('Enter the code'), findsOneWidget);
    expect(find.textContaining(testPhone), findsOneWidget);
    expect(find.textContaining('Resend code in'), findsOneWidget);

    // Six digits sign in by themselves.
    await tester.enterText(find.byKey(PhoneSignInCard.codeFieldKey), '123456');
    await tester.pumpAndSettle();
    expect(rig.api.calls, contains('verify $testPhone 123456 $testDeviceId'));

    expect(find.text('Your other devices'), findsOneWidget);
    expect(find.text('Pixel 8'), findsOneWidget);
    expect(find.text('This Mac'), findsNothing, reason: 'only other devices');
    expect(find.textContaining('Dhaka, Bangladesh'), findsOneWidget);

    await tap(tester, find.widgetWithText(OutlinedButton, 'Keep'));
    expect(find.text('Kept'), findsOneWidget);

    await tap(tester, find.widgetWithText(FilledButton, 'Continue'));
    expect(find.text('Skylar for desktop'), findsOneWidget);
    expect(find.text('Sign in with your phone number'), findsNothing);
    await shutdown(tester);
  });

  testWidgets('removes a device during the review', (tester) async {
    await pumpApp(tester);
    await enterNumber(tester);
    await tester.enterText(find.byKey(PhoneSignInCard.codeFieldKey), '123456');
    await tester.pumpAndSettle();

    await tap(tester, find.widgetWithText(OutlinedButton, 'Remove'));
    expect(find.text('Remove this device?'), findsOneWidget);
    await tap(tester, find.widgetWithText(FilledButton, 'Remove'));
    expect(rig.api.calls, contains('remove android-1'));
    expect(find.text('Pixel 8'), findsNothing);
    expect(find.text('No other devices are signed in.'), findsOneWidget);
    await shutdown(tester);
  });

  testWidgets('says how many attempts are left after a wrong code', (
    tester,
  ) async {
    await pumpApp(tester);
    await enterNumber(tester);
    rig.api.verifyError = const WrongCodeException(
      message: 'wrong code; 2 attempts left',
      attemptsLeft: 2,
    );
    await tester.enterText(find.byKey(PhoneSignInCard.codeFieldKey), '000000');
    await tester.pumpAndSettle();
    expect(find.text('Wrong code. 2 attempts left.'), findsOneWidget);
    expect(find.text('Enter the code'), findsOneWidget);
    await shutdown(tester);
  });

  testWidgets('a number taken by another account says to contact support', (
    tester,
  ) async {
    await pumpApp(tester);
    await enterNumber(tester);
    rig.api.verifyError = const AccountExistsException(message: 'taken');
    await tester.enterText(find.byKey(PhoneSignInCard.codeFieldKey), '123456');
    await tester.pumpAndSettle();
    expect(
      find.text(
        'This number is already used by another account. Contact support.',
      ),
      findsOneWidget,
    );
    await shutdown(tester);
  });

  testWidgets('rate limiting shows the wait', (tester) async {
    await pumpApp(
      tester,
      setUp: (rig) => rig.api.requestError = const RateLimitedException(
        message: 'slow down',
        retryAfter: Duration(seconds: 42),
      ),
    );
    await enterNumber(tester);
    expect(find.text('Too many attempts. Try again in 42 s.'), findsOneWidget);
    await shutdown(tester);
  });

  testWidgets('an invalid number is caught before sending', (tester) async {
    await pumpApp(tester);
    await tester.enterText(find.byKey(PhoneSignInCard.numberFieldKey), '12');
    await tap(tester, find.widgetWithText(FilledButton, 'Send code'));
    expect(find.text('Enter a valid phone number.'), findsOneWidget);
    expect(rig.api.calls, isEmpty);
    await shutdown(tester);
  });

  testWidgets('phone sign-in in Arabic is right to left', (tester) async {
    await pumpApp(tester, locale: const Locale('ar'));
    expect(find.text('سجّل الدخول برقم هاتفك'), findsOneWidget);
    final title = find.text('سجّل الدخول برقم هاتفك');
    expect(Directionality.of(tester.element(title)), TextDirection.rtl);
    // The number itself stays left to right.
    final field = find.byKey(PhoneSignInCard.numberFieldKey);
    expect(Directionality.of(tester.element(field)), TextDirection.ltr);
    await shutdown(tester);
  });

  testWidgets('a saved session opens the chats directly', (tester) async {
    await pumpApp(tester, saved: savedSession());
    expect(find.text('Skylar for desktop'), findsOneWidget);
    expect(find.text('Sign in with your phone number'), findsNothing);
    expect(rig.api.calls, isNot(contains(startsWith('request'))));
    await shutdown(tester);
  });

  testWidgets('Settings, Devices: lists, removes and signs out', (
    tester,
  ) async {
    await pumpApp(tester, saved: savedSession());
    await tap(tester, find.byTooltip('Settings'));
    expect(find.text('Signed in as $testPhone'), findsOneWidget);

    await tap(tester, find.text('Devices'));
    expect(find.text('This Mac'), findsOneWidget);
    expect(find.text('This device'), findsOneWidget);
    expect(find.text('Pixel 8'), findsOneWidget);
    expect(find.textContaining('Android 15.1'), findsOneWidget);
    expect(find.textContaining('Dhaka, Bangladesh'), findsNWidgets(2));

    await tap(tester, find.widgetWithText(OutlinedButton, 'Remove'));
    await tap(tester, find.widgetWithText(FilledButton, 'Remove'));
    expect(rig.api.calls, contains('remove android-1'));
    expect(find.text('Pixel 8'), findsNothing);

    await tap(tester, find.widgetWithText(OutlinedButton, 'Sign out'));
    expect(find.text('Sign out of this computer?'), findsOneWidget);
    await tap(tester, find.widgetWithText(FilledButton, 'Sign out'));
    expect(rig.api.calls, contains('remove $testDeviceId'));
    expect(container.read(accountControllerProvider), isA<AccountSignedOut>());
    expect(find.text('Sign in with your phone number'), findsOneWidget);
    await shutdown(tester);
  });

  testWidgets('a session ended elsewhere returns to sign-in with a note', (
    tester,
  ) async {
    await pumpApp(tester, saved: savedSession());
    rig.api.revoked.add('session-1');
    await tap(tester, find.byTooltip('Settings'));
    await tap(tester, find.text('Devices'));
    expect(
      find.text('You were signed out. Sign in again to continue.'),
      findsOneWidget,
    );
    await shutdown(tester);
  });
}
