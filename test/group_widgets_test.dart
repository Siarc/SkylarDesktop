// Group chat UI on the sample repository: creating a group, the member
// panel (add and remove), rename, leave, and Arabic right to left.
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:skylar_desktop/app.dart';
import 'package:skylar_desktop/core/settings/settings_controller.dart';
import 'package:skylar_desktop/features/chats/application/chat_providers.dart';
import 'package:skylar_desktop/features/chats/data/chat_repository.dart';
import 'package:skylar_desktop/features/chats/data/mock_chat_repository.dart';
import 'package:skylar_desktop/features/linking/application/linking_controller.dart';
import 'package:skylar_desktop/features/linking/data/linking_service.dart';

void main() {
  late FakeLinkingService linking;
  late ProviderContainer container;

  Future<void> pumpApp(WidgetTester tester, {Locale? locale}) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    linking = FakeLinkingService(approvalDelay: Duration.zero);
    container = ProviderContainer(
      overrides: [
        linkingServiceProvider.overrideWithValue(linking),
        chatRepositoryProvider.overrideWith((ref) {
          final ChatRepository repo = MockChatRepository(
            tickDelay: const Duration(milliseconds: 10),
            autoReply: false,
          );
          ref.onDispose(repo.dispose);
          return repo;
        }),
      ],
    );
    if (locale != null) {
      container.read(settingsProvider.notifier).setLocale(locale);
    }
    await tester.pumpWidget(
      UncontrolledProviderScope(container: container, child: const SkylarApp()),
    );
    await tester.pumpAndSettle();
    linking.simulateScan();
    await tester.pumpAndSettle();
  }

  Future<void> shutdown(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    linking.dispose();
    container.dispose();
  }

  Future<void> createGroup(WidgetTester tester) async {
    await tester.tap(find.byKey(const ValueKey('new-group')));
    await tester.pumpAndSettle();
    final submit = find.byKey(const ValueKey('group-submit'));
    expect(tester.widget<FilledButton>(submit).onPressed, isNull);
    await tester.enterText(
      find.byKey(const ValueKey('group-name-field')),
      'Launch crew',
    );
    await tester.enterText(
      find.byKey(const ValueKey('group-account-field')),
      'bob@localhost',
    );
    await tester.tap(find.byKey(const ValueKey('group-account-add')));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<CheckboxListTile>(
            find.byKey(const ValueKey('group-pick-bob@localhost')),
          )
          .value,
      isTrue,
    );
    await tester.tap(submit);
    await tester.pumpAndSettle();
  }

  testWidgets('creates a group and opens it', (tester) async {
    await pumpApp(tester);
    await createGroup(tester);
    // The new chat is open: its header shows the name and member count.
    expect(find.text('Launch crew'), findsWidgets);
    expect(find.text('2 members'), findsOneWidget);
    expect(find.byKey(const ValueKey('group-menu')), findsOneWidget);

    await tester.enterText(find.byType(TextField).last, 'hello crew');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    await shutdown(tester);
  });

  testWidgets('member panel: add, remove, rename and leave', (tester) async {
    await pumpApp(tester);
    await createGroup(tester);

    await tester.tap(find.byKey(const ValueKey('group-members-button')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('group-members')), findsOneWidget);
    expect(find.text('You'), findsOneWidget);
    expect(find.text('Owner'), findsOneWidget);
    // We can't remove ourselves; we can remove Bob.
    expect(
      find.byKey(const ValueKey('group-remove-${MockChatRepository.selfJid}')),
      findsNothing,
    );
    await tester.tap(find.byKey(const ValueKey('group-remove-bob@localhost')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('group-remove-confirm')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('group-member-bob@localhost')),
      findsNothing,
    );

    // Add Carol back from the panel.
    await tester.tap(find.byKey(const ValueKey('group-members-add')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('group-account-field')),
      'carol@localhost',
    );
    await tester.tap(find.byKey(const ValueKey('group-account-add')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('group-submit')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('group-member-carol@localhost')),
      findsOneWidget,
    );
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();

    // Rename.
    await tester.tap(find.byKey(const ValueKey('group-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Rename group'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('group-rename-field')),
      'Crew',
    );
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.text('Crew'), findsWidgets);

    // Leave: the chat goes away.
    await tester.tap(find.byKey(const ValueKey('group-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Leave group'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('group-leave-confirm')));
    await tester.pumpAndSettle();
    expect(find.text('Crew'), findsNothing);
    await shutdown(tester);
  });

  testWidgets('group sender names show on incoming bubbles', (tester) async {
    await pumpApp(tester);
    await tester.tap(find.text('Skylar desktop team'));
    await tester.pumpAndSettle();
    // The sample group's senders, by name, with an avatar beside their run.
    expect(find.text('Omar'), findsWidgets);
    expect(find.byKey(const ValueKey('sender-avatar-m0')), findsNothing);
    await shutdown(tester);
  });

  testWidgets('the create dialog is right to left in Arabic', (tester) async {
    await pumpApp(tester, locale: const Locale('ar'));
    await tester.tap(find.byKey(const ValueKey('new-group')));
    await tester.pumpAndSettle();
    expect(find.text('مجموعة جديدة'), findsOneWidget);
    expect(find.text('اسم المجموعة'), findsOneWidget);
    final dialog = find.byKey(const ValueKey('group-members-dialog'));
    expect(Directionality.of(tester.element(dialog)), TextDirection.rtl);
    await tester.tap(find.text('إلغاء'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('group-members-dialog')), findsNothing);
    await shutdown(tester);
  });
}
