// Drives the real app UI against the local dev servers: sign in as alice,
// chat with bob (a second live XMPP session in this test), then call bob on
// LiveKit (bob joins from this test with the LiveKit SDK).
//
//   flutter test integration_test/app_e2e_test.dart -d macos \
//     --dart-define-from-file=config/dev.json
//
// Screenshots go to the app's temp directory; the path is printed.
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:livekit_client/livekit_client.dart' as lk;
import 'package:material_ui/material_ui.dart';
import 'package:skylar_desktop/app.dart';
import 'package:skylar_desktop/core/config/dev_config.dart';
import 'package:skylar_desktop/core/settings/settings_controller.dart';
import 'package:skylar_desktop/features/account/application/account_controller.dart';
import 'package:skylar_desktop/features/account/data/session_store.dart';
import 'package:skylar_desktop/features/calls/application/call_controller.dart';
import 'package:skylar_desktop/features/calls/data/dev_call_seeds.dart';
import 'package:skylar_desktop/features/calls/data/dev_livekit_token.dart';
import 'package:skylar_desktop/features/calls/data/skylar_e2ee.dart';
import 'package:skylar_desktop/features/calls/domain/call_signal.dart';
import 'package:skylar_desktop/features/chats/domain/models.dart';
import 'package:skylar_desktop/features/e2ee/data/e2ee_store.dart';
import 'package:skylar_desktop/features/chats/presentation/conversation_pane.dart';
import 'package:skylar_desktop/features/chats/presentation/widgets.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_client.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_controller.dart';
import 'package:skylar_desktop/src/rust/frb_generated.dart';

final _shotKey = GlobalKey();

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => RustLib.init());

  /// Real time passes between frames, so network events can arrive.
  Future<void> pumpUntil(
    WidgetTester tester,
    bool Function() done, {
    Duration timeout = const Duration(seconds: 20),
    String what = 'condition',
  }) async {
    final end = DateTime.now().add(timeout);
    while (!done()) {
      if (DateTime.now().isAfter(end)) fail('Timed out waiting for $what');
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pump();
    }
    await tester.pump();
  }

  Future<void> shot(WidgetTester tester, String name) async {
    await tester.pump();
    await tester.runAsync(() async {
      final boundary =
          _shotKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final image = await boundary.toImage(pixelRatio: 1);
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      final file = File('${Directory.systemTemp.path}/skylar_$name.png');
      await file.writeAsBytes(data!.buffer.asUint8List());
      // ignore: avoid_print
      print('SCREENSHOT ${file.path}');
    });
  }

  testWidgets(
    'chat with bob over XMPP, then call bob on LiveKit',
    (tester) async {
      // --- bob: a second live session, driven by the test --------------
      final bob = ProviderContainer();
      addTearDown(bob.dispose);
      bob.listen(xmppControllerProvider, (_, _) {});
      final bobXmpp = bob.read(xmppControllerProvider.notifier);
      final bobEvents = <XmppEvent>[];
      final bobSub = bobXmpp.events.listen(bobEvents.add);
      addTearDown(bobSub.cancel);
      await tester.runAsync(
        () => bobXmpp.signIn(username: 'bob', password: 'pass1234'),
      );

      // --- alice: the app ----------------------------------------------
      final app = ProviderContainer(
        overrides: [
          callPublishMediaProvider.overrideWithValue(false),
          // Start signed out, whatever phone session this Mac has saved.
          sessionStoreProvider.overrideWithValue(MemorySessionStore()),
          e2eeStoreProvider.overrideWithValue(MemoryE2eeStore()),
        ],
      );
      addTearDown(app.dispose);
      app.read(settingsProvider.notifier).setThemeMode(ThemeMode.light);
      await tester.pumpWidget(
        RepaintBoundary(
          key: _shotKey,
          child: UncontrolledProviderScope(
            container: app,
            child: const SkylarApp(),
          ),
        ),
      );
      await pumpUntil(
        tester,
        () => find.text('Developer sign-in').evaluate().isNotEmpty,
        what: 'link screen',
      );
      await shot(tester, '1_link');

      await tester.enterText(
        find.widgetWithText(TextField, 'Password'),
        'pass1234',
      );
      // The DEV card sits below phone sign-in and the QR card.
      final signIn = find.widgetWithText(FilledButton, 'Sign in');
      await tester.ensureVisible(signIn);
      await tester.pump();
      await tester.tap(signIn);
      await pumpUntil(
        tester,
        () => find.text('Bob').evaluate().isNotEmpty,
        what: 'chat list after sign-in',
      );

      // --- messaging ---------------------------------------------------
      await tester.tap(find.text('Bob'));
      await pumpUntil(
        tester,
        () => find.text('Type a message').evaluate().isNotEmpty,
        what: 'conversation',
      );
      // The developer sign-in is plain text, and the chat says so.
      // Look inside the conversation only: the sign-in screen, which also
      // mentions encryption, may still be fading out.
      Finder inChat(String text) => find.descendant(
        of: find.byType(ConversationPane),
        matching: find.text(text),
      );
      expect(inChat('Not encrypted (developer sign-in)'), findsOneWidget);
      expect(inChat('Messages are end-to-end encrypted'), findsNothing);

      final text =
          'Hello Bob, from the desktop app ${DateTime.now().millisecond}';
      await tester.enterText(
        find.widgetWithText(TextField, 'Type a message'),
        text,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);

      await pumpUntil(
        tester,
        () => bobEvents.any(
          (e) => e.kind == XmppEventKind.message && e.text == text,
        ),
        what: 'bob to receive the message',
      );
      final sent = bobEvents.firstWhere((e) => e.text == text);
      expect(sent.jid, startsWith('alice@localhost/'));

      bool hasTick(MessageStatus s) => find
          .byWidgetPredicate((w) => w is StatusTicks && w.status == s)
          .evaluate()
          .isNotEmpty;
      // bob's client sends a delivery receipt automatically. Another bob
      // client that is already showing this chat (e.g. a copy of the app
      // left open) may mark it read at once, so read counts too.
      await pumpUntil(
        tester,
        () => hasTick(MessageStatus.delivered) || hasTick(MessageStatus.read),
        what: 'delivered ticks',
      );

      // bob types, then replies.
      bobXmpp.sendChatState(to: 'alice@localhost', state: 'composing');
      await pumpUntil(
        tester,
        () => find.byType(TypingDots).evaluate().isNotEmpty,
        what: 'typing indicator',
      );
      await shot(tester, '2_typing');

      bobXmpp.sendChatMessage(
        to: 'alice@localhost',
        body: 'Hi Alice! 👋 Got it.',
      );
      await pumpUntil(
        tester,
        () => find.text('Hi Alice! 👋 Got it.').evaluate().isNotEmpty,
        what: "bob's reply in the UI",
      );
      // The chat is open, so the app sends a read marker back to bob.
      await pumpUntil(
        tester,
        () => bobEvents.any((e) => e.kind == XmppEventKind.displayed),
        what: 'read marker from the app',
      );

      // bob reads alice's message.
      bobXmpp.sendDisplayed(to: 'alice@localhost', id: sent.id!);
      await pumpUntil(
        tester,
        () => hasTick(MessageStatus.read),
        what: 'read ticks',
      );
      await shot(tester, '3_conversation');

      // --- calling -----------------------------------------------------
      // alice places a video call from the chat header; it rings bob over
      // XMPP with a fresh random room.
      await tester.tap(find.byTooltip('Video call'));
      await pumpUntil(
        tester,
        () => switch (app.read(callControllerProvider)) {
          CallActive(:final room?) =>
            room.connectionState == lk.ConnectionState.connected,
          _ => false,
        },
        timeout: const Duration(seconds: 30),
        what: 'app to join its room and ring',
      );
      expect(find.text('Calling…'), findsOneWidget);
      final invite = await () async {
        final end = DateTime.now().add(const Duration(seconds: 15));
        while (DateTime.now().isBefore(end)) {
          for (final e in bobEvents) {
            final signal = CallSignal.tryParse(e.text);
            if (e.kind == XmppEventKind.callSignal &&
                signal?.type == CallSignalType.invite) {
              return signal!;
            }
          }
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 100)),
          );
        }
        fail('bob was not rung');
      }();
      final room = invite.callId;
      expect(invite.video, isTrue);
      expect(CallSignal.isValidCallId(room), isTrue);
      final callState = app.read(callControllerProvider) as CallActive;
      expect(callState.callId, room);
      expect(callState.encrypted, isTrue, reason: 'calls are encrypted');
      expect(callState.room!.e2eeManager, isNotNull);
      await shot(tester, '4_calling');

      // bob answers: accept signal, then joins with the same encryption
      // settings (256-bit, HKDF) and the same dev seeds, from this test.
      bobXmpp.sendCallSignal(
        to: 'alice@localhost',
        payload: CallSignal(
          type: CallSignalType.accept,
          callId: room,
          at: DateTime.now(),
        ).encode(),
      );
      final bobKeys = await tester.runAsync(SkylarE2ee.createKeyProvider);
      final bobRoom = lk.Room(roomOptions: SkylarE2ee.roomOptions(bobKeys!));
      addTearDown(() => tester.runAsync(bobRoom.dispose));
      const bobIdentity = 'bob@localhost#e2e00001';
      const seeds = DevCallSeeds();
      await tester.runAsync(() async {
        await SkylarE2ee.installKey(
          bobKeys,
          identity: bobIdentity,
          seed: seeds.seedFor(callId: room, bareJid: 'bob@localhost'),
          callId: room,
        );
        await bobRoom.connect(
          DevConfig.livekitUrl!,
          mintDevLivekitToken(
            apiKey: DevConfig.livekitApiKey!,
            apiSecret: DevConfig.livekitApiSecret!,
            room: room,
            identity: bobIdentity,
            name: 'bob',
          ),
        );
        for (final p in bobRoom.remoteParticipants.values) {
          await SkylarE2ee.installKey(
            bobKeys,
            identity: p.identity,
            seed: seeds.seedFor(
              callId: room,
              bareJid: bareJidOfIdentity(p.identity),
            ),
            callId: room,
          );
        }
      });
      await pumpUntil(
        tester,
        () => switch (app.read(callControllerProvider)) {
          CallActive(phase: CallPhase.connected) => true,
          _ => false,
        },
        what: 'call to connect',
      );
      expect(
        bobRoom.remoteParticipants.keys.any(
          (id) => id.startsWith('alice@localhost#'),
        ),
        isTrue,
        reason: 'bob sees alice, identity "<bare JID>#<hex>"',
      );
      expect(find.text('End-to-end encrypted (dev keys)'), findsOneWidget);
      await shot(tester, '5_call');

      // alice hangs up; bob is told.
      await tester.tap(find.byTooltip('End call'));
      await pumpUntil(
        tester,
        () => app.read(callControllerProvider) is CallIdle,
        what: 'hang-up',
      );
      await pumpUntil(
        tester,
        () => bobEvents.any(
          (e) =>
              CallSignal.tryParse(e.text)?.type == CallSignalType.end &&
              CallSignal.tryParse(e.text)?.callId == room,
        ),
        what: 'bob to get the hang-up',
      );
      await tester.runAsync(bobRoom.disconnect);

      // The Calls tab lists it.
      await tester.tap(find.byTooltip('Calls'));
      await pumpUntil(
        tester,
        () => find.textContaining('Outgoing').evaluate().isNotEmpty,
        what: 'call history',
      );
      await shot(tester, '6_history');

      // Dark theme screenshot of the conversation.
      app.read(settingsProvider.notifier).setThemeMode(ThemeMode.dark);
      await tester.tap(find.byTooltip('Chats'));
      await pumpUntil(
        tester,
        () => find.text('Bob').evaluate().isNotEmpty,
        what: 'chats',
      );
      await tester.tap(find.text('Bob').first);
      await pumpUntil(
        tester,
        () => find.text('Hi Alice! 👋 Got it.').evaluate().isNotEmpty,
        what: 'conversation (dark)',
      );
      // Let the theme cross-fade finish.
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }
      await shot(tester, '6_dark');

      bobXmpp.signOut();
      app.read(xmppControllerProvider.notifier).signOut();
      await tester.pumpWidget(const SizedBox());
    },
    skip: !(DevConfig.xmppHost != null && DevConfig.livekitConfigured),
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
