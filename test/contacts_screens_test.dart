import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:skylar_desktop/core/server/server_errors.dart';
import 'package:skylar_desktop/core/theme/app_theme.dart';
import 'package:skylar_desktop/features/contacts/application/contacts_controller.dart';
import 'package:skylar_desktop/features/contacts/presentation/add_contact_dialog.dart';
import 'package:skylar_desktop/features/contacts/presentation/blocked_contacts_page.dart';
import 'package:skylar_desktop/features/contacts/presentation/contacts_page.dart';
import 'package:skylar_desktop/features/contacts/presentation/profile_page.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_client.dart';
import 'package:skylar_desktop/l10n/generated/app_localizations.dart';

import 'support/contacts_fakes.dart';

void main() {
  late FakeContactsTransport transport;
  late FakeLookup lookup;
  late ProviderContainer container;

  Future<void> pump(
    WidgetTester tester,
    Widget page, {
    Locale locale = const Locale('en'),
    List<dynamic> extra = const [],
    void Function(FakeContactsTransport transport)? setUp,
    bool signedIn = true,
  }) async {
    tester.view.physicalSize = const Size(1100, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    transport = FakeContactsTransport();
    setUp?.call(transport);
    lookup = FakeLookup();
    container = ProviderContainer(
      overrides: [
        ...contactsOverrides(
          transport: transport,
          lookup: lookup,
          account: signedIn ? selfJid : null,
        ),
        ...extra.cast(),
      ],
    );
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(),
          locale: locale,
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: const [
            AppLocalizations.delegate,
            ...GlobalMaterialLocalizations.delegates,
          ],
          home: Scaffold(body: page),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> shutdown(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    container.dispose();
    transport.close();
  }

  Future<void> openAddDialog(WidgetTester tester) async {
    await tester.tap(find.byKey(const ValueKey('contacts-add')));
    await tester.pumpAndSettle();
    expect(find.byType(AddContactDialog), findsOneWidget);
  }

  group('add contact', () {
    testWidgets('a number on Skylar is added; national form is normalized', (
      tester,
    ) async {
      await pump(tester, const ContactsPage());
      await openAddDialog(tester);
      await tester.enterText(
        find.byKey(AddContactDialog.numberFieldKey),
        '01898-765432',
      );
      await tester.tap(find.byKey(AddContactDialog.addButtonKey));
      await tester.pumpAndSettle();

      expect(lookup.calls, [
        [bobPhone],
      ]);
      expect(transport.calls, ['setRosterItem $bobJid', 'subscribe $bobJid']);
      expect(find.byType(AddContactDialog), findsNothing);
      expect(find.text('Request sent to +8801898765432.'), findsOneWidget);
      await shutdown(tester);
    });

    testWidgets('not on Skylar, invalid and rate limited', (tester) async {
      await pump(tester, const ContactsPage());
      await openAddDialog(tester);

      await tester.enterText(find.byKey(AddContactDialog.numberFieldKey), 'x');
      await tester.tap(find.byKey(AddContactDialog.addButtonKey));
      await tester.pumpAndSettle();
      expect(find.text('Enter a valid phone number.'), findsOneWidget);
      expect(lookup.calls, isEmpty);

      await tester.enterText(
        find.byKey(AddContactDialog.numberFieldKey),
        '+1 415 555 0000',
      );
      await tester.tap(find.byKey(AddContactDialog.addButtonKey));
      await tester.pumpAndSettle();
      expect(find.text('+14155550000 is not on Skylar yet.'), findsOneWidget);

      lookup.error = const RateLimitedException(
        message: 'limit',
        retryAfter: Duration(seconds: 30),
      );
      await tester.tap(find.byKey(AddContactDialog.addButtonKey));
      await tester.pumpAndSettle();
      expect(
        find.text('Too many attempts. Try again in 30 s.'),
        findsOneWidget,
      );
      expect(find.byType(AddContactDialog), findsOneWidget);
      expect(transport.calls, isEmpty);
      await shutdown(tester);
    });
  });

  testWidgets('requests show with Accept and Decline', (tester) async {
    await pump(tester, const ContactsPage());
    transport.vcards[carolJid] = const VCard(fullName: 'Carol');
    transport.emit(xmppEvent(XmppEventKind.subscriptionRequest, jid: carolJid));
    transport.emit(
      xmppEvent(XmppEventKind.subscriptionRequest, jid: '19999999999@x'),
    );
    await tester.pumpAndSettle();

    expect(find.text('CONTACT REQUESTS'), findsOneWidget);
    expect(find.text('Carol'), findsOneWidget);
    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey('request-$carolJid')),
        matching: find.text('Accept'),
      ),
    );
    await tester.pumpAndSettle();
    expect(transport.calls, ['approve $carolJid', 'subscribe $carolJid']);
    expect(find.text('Carol'), findsNothing);

    await tester.tap(find.text('Decline'));
    await tester.pumpAndSettle();
    expect(transport.calls.last, 'deny 19999999999@x');
    expect(find.text('CONTACT REQUESTS'), findsNothing);
    await shutdown(tester);
  });

  testWidgets('contacts list: names, status and search', (tester) async {
    await pump(tester, const ContactsPage());
    transport.rosterItems = [
      const RosterItem(
        jid: bobJid,
        subscription: 'both',
        pending: false,
        groups: [],
        approved: false,
      ),
      const RosterItem(
        jid: carolJid,
        subscription: 'none',
        pending: true,
        groups: [],
        approved: false,
      ),
    ];
    transport.vcards[bobJid] = const VCard(fullName: 'Bob');
    transport.emit(xmppEvent(XmppEventKind.rosterLoaded));
    transport.emit(
      xmppEvent(XmppEventKind.presence, jid: '$bobJid/d', available: true),
    );
    await tester.pumpAndSettle();

    expect(find.text('Bob'), findsOneWidget);
    expect(find.text('online'), findsOneWidget);
    expect(find.text('+14155552671'), findsOneWidget);
    expect(find.text('Waiting for approval'), findsOneWidget);

    await tester.enterText(find.byKey(const ValueKey('contacts-search')), 'bo');
    await tester.pumpAndSettle();
    expect(find.text('Bob'), findsOneWidget);
    expect(find.text('+14155552671'), findsNothing);
    await shutdown(tester);
    // Let the throttled profile timer of the disposed controller go.
    await tester.pump(const Duration(seconds: 4));
  });

  testWidgets('without a phone sign-in contacts are unavailable', (
    tester,
  ) async {
    await pump(tester, const ContactsPage(), signedIn: false);
    expect(
      find.text(
        'Contacts are available after you sign in with your phone number.',
      ),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('contacts-add')), findsNothing);
    await shutdown(tester);
  });

  testWidgets('profile: loads, picks a photo, saves name and photo', (
    tester,
  ) async {
    final photo = Uint8List.fromList([0xff, 0xd8, 1, 2]);
    await pump(
      tester,
      const ProfilePage(),
      extra: [
        avatarPickerProvider.overrideWithValue(
          () async => Uint8List.fromList([5, 5, 5]),
        ),
        avatarPreparerProvider.overrideWithValue((_) async => photo),
      ],
      setUp: (t) => t.vcards[null] = const VCard(fullName: 'Old name'),
    );
    expect(find.widgetWithText(TextField, 'Old name'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('profile-change-photo')));
    await tester.pumpAndSettle();
    expect(find.text('Remove photo'), findsOneWidget);

    await tester.enterText(find.byKey(ProfilePage.nameFieldKey), 'New name');
    await tester.tap(find.byKey(ProfilePage.saveButtonKey));
    await tester.pumpAndSettle();
    expect(transport.savedVcard?.fullName, 'New name');
    expect(transport.savedVcard?.photo, photo);
    expect(transport.savedVcard?.photoType, 'image/jpeg');
    expect(find.text('Profile saved.'), findsOneWidget);
    expect(
      container.read(contactsControllerProvider).ownProfile?.name,
      'New name',
    );
    await shutdown(tester);
  });

  testWidgets('blocked contacts list unblocks', (tester) async {
    await pump(tester, const BlockedContactsPage());
    expect(find.text("You haven't blocked anyone."), findsOneWidget);

    transport.emit(xmppEvent(XmppEventKind.blocked, items: [bobJid]));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('blocked-$bobJid')), findsOneWidget);

    await tester.tap(find.text('Unblock'));
    await tester.pumpAndSettle();
    expect(transport.calls, ['unblock $bobJid']);
    expect(find.text("You haven't blocked anyone."), findsOneWidget);
    await shutdown(tester);
  });

  testWidgets('Arabic: contacts page right to left', (tester) async {
    await pump(tester, const ContactsPage(), locale: const Locale('ar'));
    expect(find.text('جهات الاتصال'), findsOneWidget);
    expect(
      Directionality.of(tester.element(find.text('جهات الاتصال'))),
      TextDirection.rtl,
    );
    await shutdown(tester);
  });
}
