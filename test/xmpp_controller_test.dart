import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:skylar_desktop/features/xmpp/archive_cursor_store.dart';
import 'package:skylar_desktop/features/xmpp/outbox_store.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_client.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_controller.dart';

import 'support/xmpp_feature_stubs.dart';

class FakeXmppClient with XmppFeatureStubs implements XmppClient {
  FakeXmppClient(this.config);

  final XmppConfig config;
  final events$ = StreamController<XmppEvent>();
  final sent = <(String, String)>[];
  final payloads = <(String, String, StoreHint, bool)>[];
  final fallbacks = <(String?, String?)>[];
  final registered = <String>[];
  List<OutboxEntry> pending = [];
  List<OutboxEntry>? restored;
  int reconnects = 0;
  bool closed = false;

  void emit(XmppEventKind kind, {String? jid, String? text}) => events$.add(
    XmppEvent(
      kind: kind,
      jid: jid,
      id: null,
      text: text,
      resumed: false,
      available: false,
      namespace: null,
    ),
  );

  /// Archive requests: `catchUp` after-ids, and `mamQuery` queries.
  final catchUps = <String?>[];
  final mamQueries = <MamQuery>[];

  /// Pages the archive answers with, in order (then empty and complete).
  final archivePages = <MamPage>[];

  /// While set, archive requests wait for it.
  Completer<void>? archiveGate;

  /// Set: archive requests fail with it.
  Object? archiveError;

  Future<MamPage> _nextPage() async {
    await archiveGate?.future;
    if (archiveError case final e?) throw e;
    return archivePages.isEmpty
        ? const MamPage(queryId: 'q', complete: true, messages: [])
        : archivePages.removeAt(0);
  }

  @override
  Future<MamPage> catchUp({String? afterId, int limit = 0}) {
    catchUps.add(afterId);
    return _nextPage();
  }

  @override
  Future<MamPage> mamQuery(MamQuery query) {
    mamQueries.add(query);
    return _nextPage();
  }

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
  String sendPayload({
    required String to,
    required String xml,
    StoreHint storeHint = StoreHint.none,
    bool outbox = true,
    String? fallbackBody,
    String? encryptionName,
  }) {
    payloads.add((to, xml, storeHint, outbox));
    fallbacks.add((fallbackBody, encryptionName));
    return 'p${payloads.length}';
  }

  @override
  void registerPayloadNamespace(String ns) => registered.add(ns);

  @override
  Future<int> ping() async => 7;

  @override
  void reconnectNow() => reconnects++;

  @override
  List<OutboxEntry> outbox() => pending;

  @override
  void restoreOutbox(List<OutboxEntry> entries) => restored = entries;

  @override
  void close() => closed = true;
}

OutboxEntry entry(String id) => OutboxEntry(
  id: id,
  to: 'bob@localhost',
  stanza: '<message id="$id"/>',
  createdMs: BigInt.from(1),
  attempts: 0,
);

void main() {
  late FakeXmppClient client;
  late ProviderContainer container;
  late MemoryOutboxStore store;
  late MemoryArchiveCursorStore cursors;
  late StreamController<Object?> network;

  setUp(() {
    store = MemoryOutboxStore();
    cursors = MemoryArchiveCursorStore();
    network = StreamController<Object?>.broadcast();
    container = ProviderContainer(
      overrides: [
        xmppServerProvider.overrideWithValue((
          host: '10.0.0.5',
          port: 5222,
          domain: 'localhost',
          plaintext: true,
          directTls: false,
          pins: const [],
        )),
        outboxStoreProvider.overrideWithValue(store),
        archiveCursorStoreProvider.overrideWithValue(cursors),
        networkChangesProvider.overrideWithValue(network.stream),
        xmppClientFactoryProvider.overrideWithValue(
          (config) => client = FakeXmppClient(config),
        ),
      ],
    );
    container.listen(xmppControllerProvider, (_, _) {});
  });
  tearDown(() {
    container.dispose();
    network.close();
  });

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

  test('rejected credentials end the session as auth-failed', () async {
    final result = controller().signIn(username: 'alice', token: 'old');
    await Future<void>.delayed(Duration.zero);
    client.emit(XmppEventKind.authFailed, text: 'not-authorized');
    await expectLater(result, throwsA(isA<StateError>()));
    final state = container.read(xmppControllerProvider);
    expect(state, isA<XmppAuthFailed>());
    expect((state as XmppAuthFailed).account, 'alice@localhost');
    expect(client.closed, isTrue);
  });

  test('a rejection after sign-in also ends the session', () async {
    final result = controller().signIn(username: 'alice', token: 't');
    client.emit(XmppEventKind.online, jid: 'alice@localhost/abc');
    await result;
    client.emit(XmppEventKind.authFailed, text: 'token revoked');
    await Future<void>.delayed(Duration.zero);
    expect(container.read(xmppControllerProvider), isA<XmppAuthFailed>());
    expect(client.closed, isTrue);
  });

  test('being replaced by another session stops and is logged', () async {
    final result = controller().signIn(
      username: 'alice',
      token: 't',
      resource: 'dev-1',
    );
    client.emit(XmppEventKind.online, jid: 'alice@localhost/dev-1');
    await result;
    client.emit(XmppEventKind.replaced, text: 'Replaced by new connection');
    await Future<void>.delayed(Duration.zero);
    final state = container.read(xmppControllerProvider);
    expect(state, isA<XmppReplaced>());
    expect((state as XmppReplaced).account, 'alice@localhost');
    expect(state.message, 'Replaced by new connection');
    expect(client.closed, isTrue);
    expect(
      container.read(xmppLogProvider).map((e) => e.text),
      contains('Replaced by another session: Replaced by new connection'),
    );
  });

  test('being replaced during sign-in fails the sign-in', () async {
    final result = controller().signIn(username: 'alice', password: 'pw');
    await Future<void>.delayed(Duration.zero);
    client.emit(XmppEventKind.replaced);
    await expectLater(result, throwsA(isA<StateError>()));
    expect(container.read(xmppControllerProvider), isA<XmppReplaced>());
  });

  test('unstable and stable update the online state', () async {
    final result = controller().signIn(username: 'alice', password: 'pw');
    client.emit(XmppEventKind.online, jid: 'alice@localhost/abc');
    await result;

    client.emit(XmppEventKind.unstable, text: 'acks are late');
    await Future<void>.delayed(Duration.zero);
    var state = container.read(xmppControllerProvider) as XmppOnline;
    expect(state.unstable, 'acks are late');

    client.emit(XmppEventKind.stable);
    await Future<void>.delayed(Duration.zero);
    state = container.read(xmppControllerProvider) as XmppOnline;
    expect(state.unstable, isNull);
  });

  test('a retry reason is kept while connecting', () async {
    controller().signIn(username: 'alice', password: 'pw').ignore();
    await Future<void>.delayed(Duration.zero);
    client.emit(
      XmppEventKind.connecting,
      text: 'Connection refused; retrying in 2 s',
    );
    await Future<void>.delayed(Duration.zero);
    final state = container.read(xmppControllerProvider) as XmppConnecting;
    expect(state.lastError, 'Connection refused; retrying in 2 s');
  });

  test('the saved outbox is restored and changes are saved', () async {
    await store.save('alice@localhost', [entry('m1')]);
    final result = controller().signIn(username: 'alice', password: 'pw');
    await Future<void>.delayed(Duration.zero);
    expect(client.restored?.map((e) => e.id), ['m1']);

    client.emit(XmppEventKind.online, jid: 'alice@localhost/abc');
    await result;
    client.pending = [entry('m2')];
    client.emit(XmppEventKind.outboxChanged);
    await Future<void>.delayed(Duration.zero);
    expect((await store.load('alice@localhost')).map((e) => e.id), ['m2']);
    expect(await store.load('bob@localhost'), isEmpty);
  });

  test('a network change reconnects at once', () async {
    final result = controller().signIn(username: 'alice', password: 'pw');
    client.emit(XmppEventKind.online, jid: 'alice@localhost/abc');
    await result;
    network.add(null);
    await Future<void>.delayed(Duration.zero);
    expect(client.reconnects, 1);

    controller().signOut();
    network.add(null);
    await Future<void>.delayed(Duration.zero);
    expect(client.reconnects, 1);
  });

  test('payload namespaces carry over to the session config', () async {
    controller().registerPayloadNamespace('urn:skylar:test:0');
    final result = controller().signIn(username: 'alice', password: 'pw');
    expect(client.config.payloadNamespaces, ['urn:skylar:test:0']);
    controller().registerPayloadNamespace('urn:skylar:other:0');
    expect(client.registered, ['urn:skylar:other:0']);

    client.emit(XmppEventKind.online, jid: 'alice@localhost/abc');
    await result;
    final id = controller().sendPayload(
      to: 'bob@localhost',
      xml: '<x xmlns="urn:skylar:test:0"/>',
      storeHint: StoreHint.noStore,
      outbox: false,
    );
    expect(id, 'p1');
    expect(client.payloads.single.$3, StoreHint.noStore);
    expect(client.payloads.single.$4, isFalse);
    expect(client.fallbacks.single, (null, null));

    controller().sendPayload(
      to: 'bob@localhost',
      xml: '<x xmlns="urn:skylar:test:0"/>',
      fallbackBody: 'This message is end-to-end encrypted.',
      encryptionName: 'Skylar',
    );
    expect(client.fallbacks.last, (
      'This message is end-to-end encrypted.',
      'Skylar',
    ));
  });

  test('contact, profile and archive calls go to the session', () async {
    expect(controller().roster(), isEmpty, reason: 'no session yet');
    expect(() => controller().subscribe('bob@localhost'), throwsStateError);

    final result = controller().signIn(username: 'alice', password: 'pw');
    client.emit(XmppEventKind.online, jid: 'alice@localhost/abc');
    await result;

    await controller().setRosterItem('bob@localhost', name: 'Bob');
    expect(controller().roster().single.name, 'Bob');
    controller().subscribe('bob@localhost');
    controller().approveSubscription('bob@localhost');
    controller().setPresence(PresenceShow.away, status: 'lunch');
    await controller().block(['spam@localhost']);
    expect(await controller().blocklist(), ['spam@localhost']);
    await controller().unblock(const []);
    expect(await controller().blocklist(), isEmpty);
    await controller().setVcard(const VCard(fullName: 'Alice'));
    expect((await controller().getVcard()).fullName, 'Alice');
    expect((await controller().catchUp(afterId: 'sid-1')).complete, isTrue);
    expect(
      controller().sendReaction(
        to: 'bob@localhost',
        target: 'm1',
        emojis: const ['👍'],
      ),
      startsWith('reaction'),
    );
    expect(client.featureCalls, [
      'setRosterItem bob@localhost',
      'subscribe bob@localhost',
      'approve bob@localhost',
      'presence away lunch 0',
      'reaction',
    ]);
  });

  test('the client state carries over to later sessions', () async {
    controller().setClientActive(false);
    var result = controller().signIn(username: 'alice', password: 'pw');
    await Future<void>.delayed(Duration.zero);
    expect(client.clientActive, isFalse);
    client.emit(XmppEventKind.online, jid: 'alice@localhost/abc');
    await result;

    controller().setClientActive(true);
    expect(client.clientActive, isTrue);
    result = controller().signIn(username: 'alice', password: 'pw');
    await Future<void>.delayed(Duration.zero);
    expect(client.clientActive, isNull, reason: 'active is the default');
    client.emit(XmppEventKind.online, jid: 'alice@localhost/abc');
    await result;
  });

  test('blocklist and roster events are logged', () async {
    final result = controller().signIn(username: 'alice', password: 'pw');
    client.emit(XmppEventKind.online, jid: 'alice@localhost/abc');
    await result;
    client.events$.add(
      const XmppEvent(
        kind: XmppEventKind.blocked,
        resumed: false,
        available: false,
        items: ['spam@localhost'],
      ),
    );
    client.emit(XmppEventKind.subscriptionRequest, jid: 'bob@localhost');
    await Future<void>.delayed(Duration.zero);
    expect(
      container.read(xmppLogProvider).map((e) => e.text),
      containsAll([
        'Blocked spam@localhost',
        'bob@localhost asks to see our presence',
      ]),
    );
  });

  group('catch-up from the archive', () {
    XmppEvent online({bool resumed = false}) => XmppEvent(
      kind: XmppEventKind.online,
      jid: 'alice@localhost/abc',
      resumed: resumed,
      available: false,
    );

    XmppEvent chat(String id, {String? archiveId, bool outgoing = false}) =>
        XmppEvent(
          kind: XmppEventKind.message,
          jid: outgoing ? 'alice@localhost/phone' : 'bob@localhost/x',
          to: outgoing ? 'bob@localhost' : 'alice@localhost',
          id: id,
          originId: id,
          stanzaId: archiveId,
          outgoing: outgoing,
          text: 'text $id',
          resumed: false,
          available: false,
        );

    MamPage page(List<XmppEvent> messages, {bool complete = true}) => MamPage(
      queryId: 'q',
      complete: complete,
      last: messages.isEmpty ? null : messages.last.stanzaId,
      messages: messages,
    );

    Future<void> settle() => Future<void>.delayed(Duration.zero);

    Future<void> signedIn() async {
      final result = controller().signIn(username: 'alice', password: 'pw');
      client.events$.add(online());
      await result;
      await settle();
    }

    Future<void> reconnect({bool resumed = false}) async {
      client.emit(XmppEventKind.connecting);
      client.events$.add(online(resumed: resumed));
      await settle();
      await settle();
    }

    test('nothing to catch up on the very first session', () async {
      await signedIn();
      expect(client.catchUps, isEmpty);
      expect(client.mamQueries, isEmpty);
    });

    test('a fresh session catches up from the last archive id seen, a '
        'resumed one does not', () async {
      await signedIn();
      client.events$.add(chat('m1', archiveId: 'a1'));
      await settle();
      expect(await cursors.load('alice@localhost'), 'a1');

      await reconnect(resumed: true);
      expect(client.catchUps, isEmpty, reason: 'a resumed stream lost nothing');

      final seen = <XmppEvent>[];
      final sub = controller().events.listen(seen.add);
      addTearDown(sub.cancel);
      client.archivePages.add(
        page([
          chat('m2', archiveId: 'a2'),
          chat('m3', archiveId: 'a3', outgoing: true),
          const XmppEvent(
            kind: XmppEventKind.callSignal,
            jid: 'bob@localhost/x',
            id: 'ring',
            stanzaId: 'a4',
            resumed: false,
            available: false,
          ),
        ]),
      );
      await reconnect();
      expect(client.catchUps, ['a1']);
      final archived = seen.where((e) => e.stanzaId != null).toList();
      expect(archived.map((e) => e.id), ['m1', 'm2', 'm3']);
      expect(archived.last.outgoing, isTrue);
      expect(
        seen.where((e) => e.kind == XmppEventKind.callSignal),
        isEmpty,
        reason: 'an old ring is never replayed',
      );
      expect(await cursors.load('alice@localhost'), 'a4');
      expect(
        container.read(xmppLogProvider).map((e) => e.text),
        contains('Caught up 2 message(s) from the archive'),
      );

      // Late listeners (the chat screen) get the caught-up messages too.
      final late = <String?>[];
      final sub2 = controller().events.listen((e) => late.add(e.id));
      addTearDown(sub2.cancel);
      await settle();
      expect(late, containsAllInOrder(['m1', 'm2', 'm3']));
    });

    test('pages until the archive is complete', () async {
      await cursors.save('alice@localhost', 'a0');
      final result = controller().signIn(username: 'alice', password: 'pw');
      client.archivePages
        ..add(page([chat('m1', archiveId: 'a1')], complete: false))
        ..add(page([chat('m2', archiveId: 'a2')]));
      client.events$.add(online());
      await result;
      await settle();
      expect(client.catchUps, ['a0', 'a1'], reason: 'stored id after restart');
      expect(await cursors.load('alice@localhost'), 'a2');
    });

    test(
      'without any archive id, a later session catches up by time',
      () async {
        await signedIn();
        client.archivePages.add(page([chat('m1', archiveId: 'a1')]));
        await reconnect();
        expect(client.catchUps, isEmpty);
        final query = client.mamQueries.single;
        expect(query.startMs, isNotNull);
        expect(query.after, isNull);
        expect(await cursors.load('alice@localhost'), 'a1');
      },
    );

    test('a live message newer than the archive keeps its id', () async {
      await signedIn();
      client.events$.add(chat('m1', archiveId: 'a1'));
      await settle();
      client.archiveGate = Completer<void>();
      client.archivePages.add(page([chat('m2', archiveId: 'a2')]));
      await reconnect();
      // While the archive answers, a new message arrives live.
      client.events$.add(chat('m3', archiveId: 'a3'));
      await settle();
      client.archiveGate!.complete();
      await settle();
      await settle();
      expect(await cursors.load('alice@localhost'), 'a3');
    });

    test('each joined room catches up from its own archive', () async {
      const room = 'g-1@groups.localhost';
      XmppEvent groupMessage(String id, String archiveId) => XmppEvent(
        kind: XmppEventKind.message,
        jid: '$room/bob',
        id: id,
        originId: id,
        stanzaId: archiveId,
        text: 'text $id',
        room: room,
        nick: 'bob',
        realJid: 'bob@localhost',
        groupchat: true,
        resumed: false,
        available: false,
      );
      XmppEvent joined() => const XmppEvent(
        kind: XmppEventKind.roomJoined,
        room: room,
        nick: 'alice',
        resumed: false,
        available: false,
      );

      await signedIn();
      client.events$.add(chat('m1', archiveId: 'a1'));
      await settle();
      final seen = <String?>[];
      final sub = controller().events.listen((e) => seen.add(e.id));
      addTearDown(sub.cancel);

      // First join: nothing known, the newest page of history.
      client.roomArchive[room] = [
        groupMessage('g1', 'r1'),
        groupMessage('g2', 'r2'),
      ];
      client.events$.add(joined());
      await settle();
      await settle();
      expect(client.featureCalls, contains('roomMamQuery $room 50'));
      expect(seen, containsAllInOrder(['g1', 'g2']));
      expect(await cursors.load('alice@localhost#room:$room'), 'r2');
      // A room's archive ids never move our own account's cursor.
      expect(await cursors.load('alice@localhost'), 'a1');

      client.events$.add(groupMessage('g3', 'r3'));
      await settle();
      expect(await cursors.load('alice@localhost#room:$room'), 'r3');
      expect(await cursors.load('alice@localhost'), 'a1');

      // The rejoin after a fresh session: from the last id seen there.
      client.roomArchive[room] = [groupMessage('g4', 'r4')];
      client.events$.add(joined());
      await settle();
      await settle();
      expect(client.featureCalls, contains('roomCatchUp $room r3'));
      expect(seen, contains('g4'));
      expect(await cursors.load('alice@localhost#room:$room'), 'r4');
    });

    test('a failed catch-up is logged and keeps the old id', () async {
      await signedIn();
      client.events$.add(chat('m1', archiveId: 'a1'));
      await settle();
      client.archiveError = StateError('iq');
      await reconnect();
      await settle();
      expect(await cursors.load('alice@localhost'), 'a1');
      expect(
        container.read(xmppLogProvider).map((e) => e.text),
        contains(startsWith('Catch-up from the archive failed')),
      );
    });
  });
}
