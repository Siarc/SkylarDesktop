// The conversation's message actions (context menu, hover bar, reply,
// edit, delete, reactions) over the sample chats, in English and Arabic.
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:skylar_desktop/app.dart';
import 'package:skylar_desktop/core/settings/settings_controller.dart';
import 'package:skylar_desktop/features/chats/application/chat_providers.dart';
import 'package:skylar_desktop/features/chats/data/chat_repository.dart';
import 'package:skylar_desktop/features/chats/data/mock_chat_repository.dart';
import 'package:skylar_desktop/features/chats/presentation/conversation_pane.dart';
import 'package:skylar_desktop/features/linking/application/linking_controller.dart';
import 'package:skylar_desktop/features/linking/data/linking_service.dart';

const incoming = 'Perfect. Does linking with the phone work yet?';
const outgoing = 'Yes, 11am. I will bring the desktop build.';

void main() {
  late FakeLinkingService linking;
  late ProviderContainer container;

  /// The app with the sample chats, signed in, Rahim's chat open.
  Future<void> openChat(WidgetTester tester, {Locale? locale}) async {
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
    await tester.tap(find.text('Rahim Uddin').first);
    await tester.pumpAndSettle();
  }

  Future<void> shutdown(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    linking.dispose();
    container.dispose();
  }

  Finder inPane(Finder f) =>
      find.descendant(of: find.byType(ConversationPane), matching: f);

  Finder bubble(String text) => find.byWidgetPredicate(
    (w) => w is MessageBubble && w.message.text == text,
  );

  Future<void> rightClick(WidgetTester tester, String text) async {
    await tester.tap(inPane(find.text(text)), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
  }

  Finder composer() => inPane(find.byType(TextField));

  testWidgets('the context menu offers edit only on our own text', (
    tester,
  ) async {
    await openChat(tester);
    await rightClick(tester, incoming);
    for (final label in ['Reply', 'React', 'Copy', 'Delete']) {
      expect(find.text(label), findsOneWidget, reason: label);
    }
    expect(find.text('Edit'), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    await rightClick(tester, outgoing);
    expect(find.text('Edit'), findsOneWidget);
    await tester.tap(find.text('Edit'));
    await tester.pumpAndSettle();
    expect(inPane(find.text('Edit message')), findsOneWidget);
    expect(tester.widget<TextField>(composer()).controller!.text, outgoing);
    await tester.enterText(composer(), 'Yes, 11:30 now.');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(inPane(find.text('Yes, 11:30 now.')), findsOneWidget);
    expect(inPane(find.text('edited')), findsOneWidget);
    expect(inPane(find.text('Edit message')), findsNothing);
    expect(tester.widget<TextField>(composer()).controller!.text, isEmpty);
    await shutdown(tester);
  });

  testWidgets('quick reactions toggle a chip with a count', (tester) async {
    await openChat(tester);
    await rightClick(tester, incoming);
    await tester.tap(find.byKey(const ValueKey('quick-reaction-❤️')));
    await tester.pumpAndSettle();
    final chip = inPane(find.byKey(const ValueKey('reaction-chip-❤️')));
    expect(chip, findsOneWidget);
    // Tapping our own chip removes it.
    await tester.tap(chip);
    await tester.pumpAndSettle();
    expect(chip, findsNothing);

    // The hover bar (shown while the pointer is over the message) opens
    // the picker with more.
    final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await gesture.addPointer(location: tester.getCenter(bubble(incoming)));
    addTearDown(gesture.removePointer);
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: bubble(incoming),
        matching: find.byKey(const ValueKey('hover-react')),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('reaction-picker')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('reaction-🔥')));
    await tester.pumpAndSettle();
    expect(inPane(find.byKey(const ValueKey('reaction-chip-🔥'))), findsOne);
    await shutdown(tester);
  });

  testWidgets('a reply quotes the original above the composer and in the '
      'bubble', (tester) async {
    await openChat(tester);
    await tester.longPress(inPane(find.text(incoming)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Reply'));
    await tester.pumpAndSettle();
    expect(inPane(find.text('Replying to Rahim Uddin')), findsOneWidget);

    // Escape leaves reply mode; reply again and send.
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(inPane(find.text('Replying to Rahim Uddin')), findsNothing);
    await rightClick(tester, incoming);
    await tester.tap(find.text('Reply'));
    await tester.pumpAndSettle();

    await tester.enterText(composer(), 'It does!');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(inPane(find.text('Replying to Rahim Uddin')), findsNothing);
    final reply = bubble('It does!');
    expect(reply, findsOneWidget);
    final quote = find.descendant(
      of: reply,
      matching: find.textContaining('Does linking'),
    );
    expect(quote, findsOneWidget);
    // Tapping the quote scrolls to the original and tints it briefly.
    await tester.tap(quote);
    await tester.pump(const Duration(milliseconds: 400));
    expect(tester.widget<MessageBubble>(bubble(incoming)).highlighted, isTrue);
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    await shutdown(tester);
  });

  testWidgets('delete for everyone and delete for me', (tester) async {
    await openChat(tester);
    await rightClick(tester, outgoing);
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('delete-for-everyone')));
    await tester.pumpAndSettle();
    expect(inPane(find.text(outgoing)), findsNothing);
    expect(
      inPane(find.textContaining('This message was deleted')),
      findsOneWidget,
    );

    // Someone else's message: only "for me".
    await rightClick(tester, incoming);
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('delete-for-everyone')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('delete-for-me')));
    await tester.pumpAndSettle();
    expect(find.text(incoming), findsNothing, reason: 'also in the list');
    await shutdown(tester);
  });

  testWidgets('Arabic: menu, reactions and hover bar are right to left', (
    tester,
  ) async {
    await openChat(tester, locale: const Locale('ar'));
    final pane = find.byType(ConversationPane);
    expect(Directionality.of(tester.element(pane)), TextDirection.rtl);

    await rightClick(tester, outgoing);
    for (final label in ['رد', 'تفاعل', 'نسخ', 'تعديل', 'حذف']) {
      expect(find.text(label), findsOneWidget, reason: label);
    }
    await tester.tap(find.byKey(const ValueKey('quick-reaction-👍')));
    await tester.pumpAndSettle();

    // Our bubble sits at the start of the reading direction's end: the
    // left in Arabic. The hover bar is on its inner (right) side, and the
    // reaction chip lines up with the bubble's left edge.
    final out = bubble(outgoing);
    final text = tester.getRect(inPane(find.text(outgoing)));
    final bar = tester.getRect(
      find.descendant(
        of: out,
        matching: find.byKey(const ValueKey('hover-react')),
      ),
    );
    expect(text.center.dx, lessThan(640));
    expect(bar.left, greaterThan(text.right));
    final chip = tester.getRect(
      find.descendant(
        of: out,
        matching: find.byKey(const ValueKey('reaction-chip-👍')),
      ),
    );
    expect(chip.left, lessThan(text.left));
    expect(chip.top, greaterThan(text.bottom));

    // Incoming: on the right, hover bar on its left.
    final inText = tester.getRect(inPane(find.text(incoming)));
    final inBar = tester.getRect(
      find.descendant(
        of: bubble(incoming),
        matching: find.byKey(const ValueKey('hover-react')),
      ),
    );
    expect(inBar.right, lessThan(inText.left));

    // The delete dialog is in Arabic too.
    await rightClick(tester, outgoing);
    await tester.tap(find.text('حذف'));
    await tester.pumpAndSettle();
    expect(find.text('حذف لدى الجميع'), findsOneWidget);
    expect(find.text('حذف لديّ'), findsOneWidget);
    await tester.tap(find.text('إلغاء'));
    await tester.pumpAndSettle();
    await shutdown(tester);
  });
}
