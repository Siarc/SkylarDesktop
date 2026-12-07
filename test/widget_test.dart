import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:skylar_desktop/app.dart';
import 'package:skylar_desktop/core/settings/settings_controller.dart';
import 'package:skylar_desktop/features/chats/application/chat_providers.dart';
import 'package:skylar_desktop/features/chats/data/chat_repository.dart';
import 'package:skylar_desktop/features/chats/data/mock_chat_repository.dart';
import 'package:skylar_desktop/features/chats/presentation/conversation_pane.dart';
import 'package:skylar_desktop/features/chats/presentation/widgets.dart';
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
  }

  /// Must run inside the test body: flutter_test checks for pending timers
  /// before addTearDown callbacks run.
  Future<void> shutdown(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    linking.dispose();
    container.dispose();
  }

  Future<void> link(WidgetTester tester) async {
    linking.simulateScan();
    await tester.pumpAndSettle();
  }

  testWidgets('starts on the QR link screen until the phone approves', (
    tester,
  ) async {
    await pumpApp(tester);
    expect(find.byType(QrImageView), findsOneWidget);
    expect(find.text('Use Skylar on this computer'), findsOneWidget);

    await link(tester);
    expect(find.byType(QrImageView), findsNothing);
    expect(find.text('Skylar for desktop'), findsOneWidget);
    expect(find.text('Rahim Uddin'), findsOneWidget);
    await shutdown(tester);
  });

  testWidgets('opens a chat and sends a message with Enter', (tester) async {
    await pumpApp(tester);
    await link(tester);

    await tester.tap(find.text('Rahim Uddin'));
    await tester.pumpAndSettle();
    expect(find.byType(ConversationPane), findsOneWidget);
    expect(
      find.text('Perfect. Does linking with the phone work yet?'),
      findsWidgets,
    );

    await tester.enterText(
      find.descendant(
        of: find.byType(ConversationPane),
        matching: find.byType(TextField),
      ),
      'Hello from desktop',
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pumpAndSettle();

    // Shown in the bubble and as the chat list preview.
    expect(find.text('Hello from desktop'), findsNWidgets(2));
    expect(find.byIcon(Icons.done_all_rounded), findsWidgets);
    await shutdown(tester);
  });

  testWidgets('Arabic lays the app out right to left', (tester) async {
    await pumpApp(tester, locale: const Locale('ar'));
    await link(tester);

    final logo = find.byType(SkylarLogo).first;
    expect(Directionality.of(tester.element(logo)), TextDirection.rtl);
    expect(find.text('الدردشات'), findsOneWidget);

    // The sidebar sits on the right in RTL.
    expect(tester.getCenter(logo).dx, greaterThan(640));
    await shutdown(tester);
  });

  testWidgets('unlinking returns to the link screen', (tester) async {
    await pumpApp(tester);
    await link(tester);

    await tester.tap(find.byTooltip('Settings'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Log out of this computer'));
    await tester.pumpAndSettle();

    expect(container.read(linkingControllerProvider), isA<LinkShowingCode>());
    expect(find.byType(QrImageView), findsOneWidget);
    await shutdown(tester);
  });
}
