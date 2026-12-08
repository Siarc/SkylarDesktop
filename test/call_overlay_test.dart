import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:skylar_desktop/core/theme/app_theme.dart';
import 'package:skylar_desktop/features/calls/application/call_controller.dart';
import 'package:skylar_desktop/features/calls/domain/call_record.dart';
import 'package:skylar_desktop/features/calls/domain/call_signal.dart';
import 'package:skylar_desktop/features/calls/presentation/call_overlay.dart';
import 'package:skylar_desktop/features/calls/presentation/calls_page.dart';
import 'package:skylar_desktop/l10n/generated/app_localizations.dart';

import 'call_controller_test.dart' show FakeCallTransport;

void main() {
  late FakeCallTransport transport;
  late ProviderContainer container;

  Future<void> pump(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    transport = FakeCallTransport();
    container = ProviderContainer(
      overrides: [
        callTransportProvider.overrideWithValue(transport),
        callAccountProvider.overrideWithValue('alice@localhost'),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(),
          localizationsDelegates: const [
            AppLocalizations.delegate,
            ...GlobalMaterialLocalizations.delegates,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          home: const Scaffold(body: CallOverlay(child: CallsPage())),
        ),
      ),
    );
  }

  testWidgets('an incoming video call offers voice or video, and declines', (
    tester,
  ) async {
    await pump(tester);
    expect(find.text('No calls yet'), findsOneWidget);

    transport.receive(
      'bob@localhost/phone',
      CallSignal(
        type: CallSignalType.invite,
        callId: CallSignal.newCallId(),
        video: true,
        at: DateTime.now(),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('Incoming video call'), findsOneWidget);
    expect(find.text('Bob'), findsOneWidget);
    expect(find.text('Answer with voice'), findsOneWidget);
    expect(find.text('Answer with video'), findsOneWidget);

    await tester.tap(find.byTooltip('Decline'));
    await tester.pump();
    expect(find.text('Incoming video call'), findsNothing);
    expect(transport.sent.single.$2.type, CallSignalType.reject);

    // The history lists it, with call-back buttons.
    expect(find.textContaining('Declined'), findsOneWidget);
    expect(container.read(callHistoryProvider).single.video, isTrue);
    expect(find.byTooltip('Voice call · Bob'), findsOneWidget);
    expect(find.byTooltip('Video call · Bob'), findsOneWidget);
  });
}
