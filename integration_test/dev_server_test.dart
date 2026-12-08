// End-to-end check against the local dev servers (docker ejabberd + LiveKit).
//
//   flutter test integration_test/dev_server_test.dart -d macos \
//     --dart-define-from-file=config/dev.json
//
// Uses the real Rust XMPP client and the real LiveKit SDK. Skips itself when
// no dev server is configured.
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:livekit_client/livekit_client.dart';
import 'package:skylar_desktop/core/config/dev_config.dart';
import 'package:skylar_desktop/features/calls/application/call_controller.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_controller.dart';
import 'package:skylar_desktop/src/rust/frb_generated.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async => RustLib.init());

  test(
    'signs in to ejabberd and pings it',
    () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.listen(xmppControllerProvider, (_, _) {});
      final xmpp = container.read(xmppControllerProvider.notifier);

      final jid = await xmpp.signIn(username: 'tonmoy', password: 'pass1234');
      expect(jid, startsWith('tonmoy@${DevConfig.xmppDomain}/'));
      expect(await xmpp.ping(), lessThan(2000));
      xmpp.sendTestMessage(to: 'topu@localhost', body: 'integration test');
      xmpp.signOut();
    },
    skip: DevConfig.xmppHost == null ? 'no dev XMPP server configured' : false,
  );

  test(
    'rejects a wrong password',
    () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.listen(xmppControllerProvider, (_, _) {});
      await expectLater(
        container
            .read(xmppControllerProvider.notifier)
            .signIn(username: 'tonmoy', password: 'wrong'),
        throwsA(isA<StateError>()),
      );
    },
    skip: DevConfig.xmppHost == null ? 'no dev XMPP server configured' : false,
  );

  test('joins a LiveKit room with a dev token', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    container.listen(callControllerProvider, (_, _) {});
    final calls = container.read(callControllerProvider.notifier);

    await calls.joinTestRoom('integration-test', publish: false);
    final state = container.read(callControllerProvider);
    expect(
      state,
      isA<CallActive>(),
      reason: state is CallEnded ? state.message : '$state',
    );
    final room = (state as CallActive).room!;
    expect(room.connectionState, ConnectionState.connected);
    expect(room.name, 'integration-test');
    await calls.hangUp();
  }, skip: DevConfig.livekitConfigured ? false : 'no dev LiveKit configured');
}
