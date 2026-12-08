import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:skylar_desktop/features/calls/application/call_controller.dart';
import 'package:skylar_desktop/features/calls/data/call_signal_channel.dart';
import 'package:skylar_desktop/features/calls/domain/call_record.dart';
import 'package:skylar_desktop/features/calls/domain/call_signal.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_client.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_controller.dart';

class FakeCallTransport implements XmppCallTransport {
  final controller = StreamController<XmppEvent>.broadcast();
  final sent = <(String to, CallSignal signal)>[];

  @override
  Stream<XmppEvent> get events => controller.stream;

  @override
  void sendCallSignal({required String to, required String payload}) =>
      sent.add((to, CallSignal.tryParse(payload)!));

  void receive(String from, CallSignal signal) => controller.add(
    XmppEvent(
      kind: XmppEventKind.callSignal,
      jid: from,
      id: 'x',
      text: signal.encode(),
      resumed: false,
      available: false,
      namespace: null,
    ),
  );
}

/// Stands in for the encrypted envelope (phone sign-in).
class FakeSecureChannel implements CallSignalChannel {
  final incoming = StreamController<IncomingCallSignal>.broadcast();
  final sent = <(String to, CallSignal signal)>[];

  @override
  Stream<IncomingCallSignal> get signals => incoming.stream;

  @override
  Future<void> send({required String to, required String payload}) async =>
      sent.add((to, CallSignal.tryParse(payload)!));
}

void main() {
  late FakeCallTransport transport;
  late ProviderContainer container;

  CallState state() => container.read(callControllerProvider);
  CallController calls() => container.read(callControllerProvider.notifier);
  List<CallRecord> history() => container.read(callHistoryProvider);
  Future<void> settle() => Future<void>.delayed(Duration.zero);

  final callId = CallSignal.newCallId();
  CallSignal signal(CallSignalType type, {DateTime? at, bool video = true}) =>
      CallSignal(
        type: type,
        callId: callId,
        video: video,
        at: at ?? DateTime.now(),
      );

  setUp(() {
    transport = FakeCallTransport();
    container = ProviderContainer(
      overrides: [
        callTransportProvider.overrideWithValue(transport),
        callAccountProvider.overrideWithValue('alice@localhost'),
        callRingTimeoutProvider.overrideWithValue(
          const Duration(milliseconds: 100),
        ),
      ],
    );
    container.listen(callControllerProvider, (_, _) {});
  });

  tearDown(() {
    container.dispose();
    transport.controller.close();
  });

  group('CallSignal', () {
    test('round-trips through JSON', () {
      final s = CallSignal.tryParse(signal(CallSignalType.invite).encode())!;
      expect(s.type, CallSignalType.invite);
      expect(s.callId, callId);
      expect(s.video, isTrue);
    });

    test('uses the Android wire names', () {
      expect(signal(CallSignalType.invite).encode(), contains('"call_inv"'));
      expect(signal(CallSignalType.accept).encode(), contains('"call_acc"'));
    });

    test('rejects garbage and foreign room names', () {
      expect(CallSignal.tryParse('not json'), isNull);
      expect(CallSignal.tryParse('{"t":"call_inv","at":1}'), isNull);
      expect(
        CallSignal.tryParse('{"t":"call_inv","room":"dm-alice-bob","at":1}'),
        isNull,
      );
      expect(
        CallSignal.tryParse('{"t":"call_xyz","room":"$callId","at":1}'),
        isNull,
      );
    });

    test('new call ids are random and valid', () {
      final a = CallSignal.newCallId();
      expect(CallSignal.isValidCallId(a), isTrue);
      expect(a, isNot(CallSignal.newCallId()));
    });
  });

  test('an invite rings, and declining tells the caller', () async {
    transport.receive('bob@localhost/phone', signal(CallSignalType.invite));
    await settle();
    final ringing = state() as CallIncoming;
    expect(ringing.peerJid, 'bob@localhost');
    expect(ringing.video, isTrue);

    calls().decline();
    expect(state(), isA<CallIdle>());
    expect(transport.sent.single.$1, 'bob@localhost');
    expect(transport.sent.single.$2.type, CallSignalType.reject);
    expect(history().single.outcome, CallOutcome.declined);
  });

  test('the caller giving up makes it a missed call', () async {
    transport.receive('bob@localhost', signal(CallSignalType.invite));
    await settle();
    transport.receive('bob@localhost', signal(CallSignalType.cancel));
    await settle();
    expect(state(), isA<CallIdle>());
    expect(history().single.outcome, CallOutcome.missed);
    expect(history().single.direction, CallDirection.incoming);
  });

  test('a cancel from someone else is ignored', () async {
    transport.receive('bob@localhost', signal(CallSignalType.invite));
    await settle();
    transport.receive('mallory@localhost', signal(CallSignalType.cancel));
    await settle();
    expect(state(), isA<CallIncoming>());
  });

  test('ringing times out as missed', () async {
    transport.receive('bob@localhost', signal(CallSignalType.invite));
    await settle();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(state(), isA<CallIdle>());
    expect(history().single.outcome, CallOutcome.missed);
  });

  test('an old invite (stored while offline) does not ring', () async {
    transport.receive(
      'bob@localhost',
      signal(
        CallSignalType.invite,
        at: DateTime.now().subtract(const Duration(minutes: 5)),
      ),
    );
    await settle();
    expect(state(), isA<CallIdle>());
    expect(history().single.outcome, CallOutcome.missed);
  });

  test('the same invite delivered twice rings once', () async {
    transport.receive('bob@localhost', signal(CallSignalType.invite));
    await settle();
    calls().decline();
    transport.receive('bob@localhost', signal(CallSignalType.invite));
    await settle();
    expect(state(), isA<CallIdle>());
  });

  test('a second caller gets busy', () async {
    transport.receive('bob@localhost', signal(CallSignalType.invite));
    await settle();
    final other = CallSignal(
      type: CallSignalType.invite,
      callId: CallSignal.newCallId(),
      at: DateTime.now(),
    );
    transport.receive('carol@localhost', other);
    await settle();
    expect((state() as CallIncoming).peerJid, 'bob@localhost');
    expect(transport.sent.single.$1, 'carol@localhost');
    expect(transport.sent.single.$2.type, CallSignalType.busy);
    expect(history().single.peerJid, 'carol@localhost');
  });

  test('our own invite (another device) does not ring', () async {
    transport.receive('alice@localhost/laptop', signal(CallSignalType.invite));
    await settle();
    expect(state(), isA<CallIdle>());
  });

  test('calling without LiveKit set up fails before ringing', () async {
    await calls().startCall('bob@localhost', video: false);
    final ended = state() as CallEnded;
    expect(ended.failed, isTrue);
    expect(transport.sent, isEmpty);
  });

  test('phone sign-in: signals only through the encrypted channel', () async {
    final channel = FakeSecureChannel();
    final secure = ProviderContainer(
      overrides: [
        callTransportProvider.overrideWithValue(transport),
        callAccountProvider.overrideWithValue('alice@localhost'),
        callSignalChannelProvider.overrideWithValue(channel),
      ],
    );
    addTearDown(secure.dispose);
    addTearDown(channel.incoming.close);
    secure.listen(callControllerProvider, (_, _) {});

    // A plain-text invite is ignored.
    transport.receive('mallory@localhost', signal(CallSignalType.invite));
    await settle();
    expect(secure.read(callControllerProvider), isA<CallIdle>());

    channel.incoming.add((
      from: 'bob@localhost',
      payload: CallSignal(
        type: CallSignalType.invite,
        callId: CallSignal.newCallId(),
        video: false,
        at: DateTime.now(),
      ).encode(),
    ));
    await settle();
    final ringing = secure.read(callControllerProvider) as CallIncoming;
    expect(ringing.peerJid, 'bob@localhost');

    secure.read(callControllerProvider.notifier).decline();
    await settle();
    expect(channel.sent.single.$1, 'bob@localhost');
    expect(channel.sent.single.$2.type, CallSignalType.reject);
    expect(transport.sent, isEmpty, reason: 'nothing in plain text');
  });
}
