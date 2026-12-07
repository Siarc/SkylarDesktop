import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_client.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_controller.dart';

class FakeXmppClient implements XmppClient {
  FakeXmppClient(this.config);

  final XmppConfig config;
  final events$ = StreamController<XmppEvent>();
  final sent = <(String, String)>[];
  bool closed = false;

  void emit(XmppEventKind kind, {String? jid, String? text}) => events$.add(
    XmppEvent(
      kind: kind,
      jid: jid,
      id: null,
      text: text,
      resumed: false,
      available: false,
    ),
  );

  @override
  Stream<XmppEvent> events() => events$.stream;

  @override
  String sendMessage({required String to, required String body}) {
    sent.add((to, body));
    return 'id-${sent.length}';
  }

  @override
  void sendChatState({required String to, required String state}) {}

  @override
  void sendDisplayed({required String to, required String id}) {}

  @override
  String sendCallSignal({required String to, required String payload}) => 'c1';

  @override
  Future<int> ping() async => 7;

  @override
  void close() => closed = true;
}

void main() {
  late FakeXmppClient client;
  late ProviderContainer container;

  setUp(() {
    container = ProviderContainer(
      overrides: [
        xmppServerProvider.overrideWithValue((
          host: '10.0.0.5',
          port: 5222,
          domain: 'localhost',
          plaintext: true,
        )),
        xmppClientFactoryProvider.overrideWithValue(
          (config) => client = FakeXmppClient(config),
        ),
      ],
    );
    container.listen(xmppControllerProvider, (_, _) {});
  });
  tearDown(() => container.dispose());

  XmppController controller() =>
      container.read(xmppControllerProvider.notifier);

  test('signs in, completing with the bound JID', () async {
    final result = controller().signIn(username: 'alice', password: 'pw');
    expect(client.config.jid, 'alice@localhost');
    expect(client.config.password, 'pw');
    expect(client.config.token, isNull);
    expect(client.config.resource, isNull);
    expect(client.config.host, '10.0.0.5');
    expect(container.read(xmppControllerProvider), isA<XmppConnecting>());

    client.emit(XmppEventKind.online, jid: 'alice@localhost/abc');
    expect(await result, 'alice@localhost/abc');
    expect(container.read(xmppControllerProvider), isA<XmppOnline>());

    expect(await controller().ping(), 7);
    controller().sendTestMessage(to: 'bob@localhost', body: 'hi');
    expect(client.sent, [('bob@localhost', 'hi')]);
  });

  test('signs in with a device token and binds the device id', () async {
    final result = controller().signIn(
      username: 'alice',
      token: 'device-pass',
      resource: 'dev-1',
    );
    expect(client.config.jid, 'alice@localhost');
    expect(client.config.token, 'device-pass');
    expect(client.config.resource, 'dev-1');
    expect(client.config.password, isEmpty);

    client.emit(XmppEventKind.online, jid: 'alice@localhost/dev-1');
    expect(await result, 'alice@localhost/dev-1');
    expect(
      container.read(xmppLogProvider).map((e) => e.text),
      contains(
        'Connecting to 10.0.0.5:5222 as alice@localhost/dev-1 '
        'with a device token',
      ),
    );
  });

  test(
    'a failed sign-in throws with the reason and closes the client',
    () async {
      final result = controller().signIn(username: 'alice', password: 'bad');
      client.emit(XmppEventKind.connectFailed, text: 'Could not sign in');
      await expectLater(result, throwsA(isA<StateError>()));
      expect(container.read(xmppControllerProvider), isA<XmppFailed>());
      expect(client.closed, isTrue);
    },
  );

  test('a dropped link shows reconnecting, then online again', () async {
    final result = controller().signIn(username: 'alice', password: 'pw');
    client.emit(XmppEventKind.online, jid: 'alice@localhost/abc');
    await result;

    client.emit(XmppEventKind.connecting);
    await Future<void>.delayed(Duration.zero);
    final reconnecting = container.read(xmppControllerProvider);
    expect(reconnecting, isA<XmppConnecting>());
    expect((reconnecting as XmppConnecting).reconnecting, isTrue);

    client.emit(XmppEventKind.online, jid: 'alice@localhost/abc');
    await Future<void>.delayed(Duration.zero);
    expect(container.read(xmppControllerProvider), isA<XmppOnline>());
  });

  test('signOut closes the client', () async {
    final result = controller().signIn(username: 'alice', password: 'pw');
    client.emit(XmppEventKind.online, jid: 'alice@localhost/abc');
    await result;
    controller().signOut();
    expect(client.closed, isTrue);
    expect(container.read(xmppControllerProvider), isA<XmppOffline>());
  });

  test('late subscribers get the session\'s earlier events', () async {
    final result = controller().signIn(username: 'alice', password: 'pw');
    client.emit(XmppEventKind.online, jid: 'alice@localhost/abc');
    client.emit(XmppEventKind.message, jid: 'bob@localhost/x', text: 'offline');
    await result;
    await Future<void>.delayed(Duration.zero);

    final seen = <XmppEventKind>[];
    final sub = controller().events.listen((e) => seen.add(e.kind));
    await Future<void>.delayed(Duration.zero);
    expect(
      seen,
      containsAllInOrder([XmppEventKind.online, XmppEventKind.message]),
    );
    await sub.cancel();
  });

  test('a second sign-in cancels the first instead of hanging it', () async {
    final first = controller().signIn(username: 'alice', password: 'pw');
    final firstClient = client;
    final second = controller().signIn(username: 'bob', password: 'pw');
    await expectLater(first, throwsA(isA<StateError>()));
    expect(firstClient.closed, isTrue);
    client.emit(XmppEventKind.online, jid: 'bob@localhost/x');
    expect(await second, 'bob@localhost/x');
  });

  test('a session that ends on its own is reported, not left online', () async {
    final result = controller().signIn(username: 'alice', password: 'pw');
    client.emit(XmppEventKind.online, jid: 'alice@localhost/abc');
    await result;
    await client.events$.close();
    await Future<void>.delayed(Duration.zero);
    expect(container.read(xmppControllerProvider), isA<XmppFailed>());
  });
}
