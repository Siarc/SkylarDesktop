// The chat repository in its end-to-end encrypted mode, through the real
// Rust core: every device has its own E2eeService and E2eeMessenger, and an
// in-memory "server" routes payload stanzas between them by bare JID, with
// optional carbons (XEP-0280) and an archive (XEP-0313) per account. Needs
// a library cargo built in rust/skylar_bridge; skips itself otherwise (see
// support/rust_e2ee.dart).
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:skylar_desktop/features/calls/data/call_signal_channel.dart';
import 'package:skylar_desktop/features/calls/domain/call_signal.dart';
import 'package:skylar_desktop/features/chats/data/xmpp_chat_repository.dart';
import 'package:skylar_desktop/features/chats/domain/models.dart';
import 'package:skylar_desktop/features/e2ee/application/e2ee_messenger.dart';
import 'package:skylar_desktop/features/e2ee/application/e2ee_service.dart';
import 'package:skylar_desktop/features/e2ee/data/e2ee_store.dart';
import 'package:skylar_desktop/features/e2ee/data/envelope_xml.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_client.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_controller.dart';

import 'support/rust_e2ee.dart';

/// One stanza a device handed to the server.
class Sent {
  Sent({
    required this.from,
    required this.to,
    required this.id,
    required this.xml,
    required this.storeHint,
    required this.outbox,
    required this.fallbackBody,
    required this.encryptionName,
  });

  final String from;
  final String to;
  final String id;
  final String xml;
  final StoreHint storeHint;
  final bool outbox;
  final String? fallbackBody;
  final String? encryptionName;
}

/// The server: delivers a payload sent to a bare JID to every online device
/// of that account except the sender. With [carbons], the sender's other
/// online devices get a sent carbon. Every stanza with the store hint goes
/// into the archive of both accounts, with an archive id.
class FakeServer {
  FakeServer({this.carbons = false});

  final bool carbons;
  final devices = <DeviceTransport>[];
  final stanzas = <Sent>[];

  /// Per account: what [XmppController]'s catch-up would get back.
  final archives = <String, List<XmppEvent>>{};
  int _archiveIds = 0;

  void deliver(DeviceTransport sender, Sent s) {
    final from = '${sender.user}/${sender.device}';
    final archiveId = s.storeHint == StoreHint.store
        ? 'a${++_archiveIds}'
        : null;
    XmppEvent event({bool outgoing = false, bool carbon = false}) => XmppEvent(
      kind: XmppEventKind.payload,
      jid: from,
      to: s.to,
      id: s.id,
      originId: s.id,
      stanzaId: archiveId,
      text: s.xml,
      namespace: EnvelopeXml.namespace,
      outgoing: outgoing,
      carbon: carbon,
      resumed: false,
      available: false,
    );
    if (archiveId != null) {
      (archives[s.to] ??= []).add(event(outgoing: s.to == sender.user));
      if (s.to != sender.user) {
        (archives[sender.user] ??= []).add(event(outgoing: true));
      }
    }
    for (final d in List.of(devices)) {
      if (identical(d, sender)) continue;
      if (d.user == s.to) {
        d.add(event());
      } else if (carbons && d.user == sender.user) {
        d.add(event(outgoing: true, carbon: true));
      }
    }
  }
}

/// One device's XMPP connection.
class DeviceTransport implements XmppChatTransport, XmppPayloadTransport {
  DeviceTransport(this.server, this.user, this.device) {
    server.devices.add(this);
  }

  final FakeServer server;
  final String user;
  final String device;
  final _events = StreamController<XmppEvent>.broadcast();
  final registered = <String>[];

  /// Anything sent outside the envelope (must stay empty when encrypted).
  final plain = <String>[];

  /// Stanza ids are unique, as the real ones (random) are.
  static int _n = 0;

  void emit(
    XmppEventKind kind, {
    String? jid,
    String? id,
    String? text,
    String? namespace,
  }) => _events.add(
    XmppEvent(
      kind: kind,
      jid: jid,
      id: id,
      text: text,
      resumed: false,
      available: false,
      namespace: namespace,
    ),
  );

  void add(XmppEvent e) => _events.add(e);

  @override
  Stream<XmppEvent> get events => _events.stream;

  @override
  String sendPayload({
    required String to,
    required String xml,
    StoreHint storeHint = StoreHint.none,
    bool outbox = true,
    String? fallbackBody,
    String? encryptionName,
  }) {
    final sent = Sent(
      from: user,
      to: to,
      id: '$device-s${++_n}',
      xml: xml,
      storeHint: storeHint,
      outbox: outbox,
      fallbackBody: fallbackBody,
      encryptionName: encryptionName,
    );
    server.stanzas.add(sent);
    Timer.run(() => server.deliver(this, sent));
    return sent.id;
  }

  @override
  void registerPayloadNamespace(String ns) => registered.add(ns);

  @override
  String sendChatMessage({required String to, required String body}) {
    plain.add('message $to $body');
    return 'plain-${++_n}';
  }

  @override
  void sendChatState({required String to, required String state}) =>
      plain.add('state $to $state');

  @override
  void sendDisplayed({required String to, required String id}) =>
      plain.add('displayed $to $id');

  @override
  String sendCorrection({
    required String to,
    required String replaces,
    required String body,
  }) {
    plain.add('correction $to $replaces $body');
    return 'plain-${++_n}';
  }

  @override
  String sendRetraction({required String to, required String target}) {
    plain.add('retraction $to $target');
    return 'plain-${++_n}';
  }

  @override
  String sendReply({
    required String to,
    required String body,
    required String replyTo,
    String? replyToJid,
  }) {
    plain.add('reply $to $body');
    return 'plain-${++_n}';
  }

  @override
  String sendReaction({
    required String to,
    required String target,
    required List<String> emojis,
  }) {
    plain.add('reaction $to $target');
    return 'plain-${++_n}';
  }
}

/// A signed-in device: keys published, messenger and chat repository.
class Device {
  Device._(this.transport, this.service, this.messenger, this.repo, this.log);

  static Future<Device> create(
    FakeServer server,
    FakeKeyDirectory dir,
    String user,
    String device,
  ) async {
    final service = E2eeService(
      ownUser: user,
      ownDevice: device,
      keys: dir,
      store: MemoryE2eeStore(),
      deviceListTtl: Duration.zero,
    );
    await dir.publish(service);
    final transport = DeviceTransport(server, user, device);
    final log = <String>[];
    final messenger = E2eeMessenger(
      transport: transport,
      service: service,
      log: log.add,
    );
    final repo = XmppChatRepository(
      transport: transport,
      selfJid: user,
      e2ee: messenger,
      log: log.add,
    );
    return Device._(transport, service, messenger, repo, log);
  }

  final DeviceTransport transport;
  final E2eeService service;
  final E2eeMessenger messenger;
  final XmppChatRepository repo;

  /// The connection-log lines (never message content).
  final List<String> log;

  Future<List<Message>> messages(String chatId) =>
      repo.watchMessages(chatId).first;

  Future<Chat> chat(String chatId) async =>
      (await repo.watchChats().first).firstWhere((c) => c.id == chatId);

  void dispose() {
    repo.dispose();
    messenger.dispose();
  }
}

/// Waits until [check] holds (the Rust calls are asynchronous).
Future<void> until(
  FutureOr<bool> Function() check, {
  String reason = 'condition',
}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (!await check()) {
    if (DateTime.now().isAfter(deadline)) fail('timed out waiting: $reason');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

const alice = 'alice@localhost';
const bob = 'bob@localhost';

Future<void> main() async {
  final skip = await loadRustOrSkipReason();

  group('encrypted chats', skip: skip, () {
    late FakeServer server;
    late FakeKeyDirectory dir;
    late Device a;
    late Device b;
    final extra = <Device>[];

    setUp(() async {
      server = FakeServer();
      dir = FakeKeyDirectory();
      a = await Device.create(server, dir, alice, 'desk');
      b = await Device.create(server, dir, bob, 'desk');
    });
    tearDown(() {
      for (final d in [a, b, ...extra]) {
        d.dispose();
      }
      extra.clear();
    });

    Future<Message> lastIn(Device d, String chatId) async =>
        (await d.messages(chatId)).last;

    test(
      'text, receipt and read marker travel only inside the envelope',
      () async {
        expect(a.transport.registered, [EnvelopeXml.namespace]);
        await a.repo.sendText(bob, ' hello bob ');

        // On the wire: one envelope with EME, store hint and the fixed body.
        final text = server.stanzas.single;
        expect(text.to, bob);
        expect(text.xml, startsWith('<skylar-enc xmlns="urn:skylar:e2ee:0">'));
        expect(text.xml, isNot(contains('hello')));
        expect(text.fallbackBody, EnvelopeXml.fallbackBody);
        expect(text.encryptionName, 'Skylar');
        expect(text.storeHint, StoreHint.store);
        expect(text.outbox, isTrue);

        await until(() async => (await b.messages(alice)).isNotEmpty);
        final got = await lastIn(b, alice);
        expect(got.text, 'hello bob');
        expect(got.outgoing, isFalse);
        expect(got.senderJid, alice);
        expect((await b.chat(alice)).encrypted, isTrue);
        expect((await b.chat(alice)).unreadCount, 1);

        // The server ack refers to the stanza; the message moves to "sent".
        final sentId = (await lastIn(a, bob)).id;
        expect(sentId, isNot(text.id));
        // B's encrypted delivery receipt arrives.
        await until(
          () async => (await lastIn(a, bob)).status == MessageStatus.delivered,
          reason: 'receipt',
        );
        final receipt = server.stanzas.last;
        expect(receipt.from, bob);
        expect(receipt.storeHint, StoreHint.noPermanentStore);
        expect(receipt.fallbackBody, isNull, reason: 'no body on control');
        a.transport.emit(XmppEventKind.acked, id: text.id);
        await Future<void>.delayed(Duration.zero);
        expect(
          (await lastIn(a, bob)).status,
          MessageStatus.delivered,
          reason: 'a late ack never moves it back',
        );

        // B reads it: an encrypted read marker.
        await b.repo.markRead(alice);
        await until(
          () async => (await lastIn(a, bob)).status == MessageStatus.read,
          reason: 'read marker',
        );
        expect((await b.chat(alice)).unreadCount, 0);

        // Nothing ever went out in plain text.
        expect(a.transport.plain, isEmpty);
        expect(b.transport.plain, isEmpty);
      },
    );

    test('a server ack moves the message to sent', () async {
      await a.repo.sendText(bob, 'ack me');
      a.transport.emit(XmppEventKind.acked, id: server.stanzas.single.id);
      await until(
        () async =>
            (await a.messages(bob)).single.status != MessageStatus.sending,
      );
      // The receipt may already have arrived; either way it moved forward.
      expect(
        (await a.messages(bob)).single.status.index,
        greaterThanOrEqualTo(MessageStatus.sent.index),
      );
    });

    test('a reply and typing, both ways', () async {
      await a.repo.sendText(bob, 'question');
      await until(() async => (await b.messages(alice)).isNotEmpty);

      b.repo.setTyping(alice, true);
      await until(() async => (await a.chat(bob)).typing, reason: 'typing');
      final typing = server.stanzas.lastWhere((s) => s.from == bob);
      expect(typing.storeHint, StoreHint.noStore);
      expect(typing.outbox, isFalse);
      expect(typing.fallbackBody, isNull);

      await b.repo.sendText(alice, 'answer');
      await until(() async => (await a.messages(bob)).length == 2);
      final answer = await lastIn(a, bob);
      expect(answer.text, 'answer');
      expect(answer.outgoing, isFalse);
      expect((await a.chat(bob)).typing, isFalse, reason: 'a message ends it');
      expect(b.transport.plain, isEmpty);
    });

    test(
      'an envelope that fails to decrypt shows a placeholder, once',
      () async {
        for (var i = 0; i < 2; i++) {
          b.transport.emit(
            XmppEventKind.payload,
            jid: '$alice/desk',
            id: 'garbage-1',
            text: '<skylar-enc xmlns="urn:skylar:e2ee:0">AQIDBA==</skylar-enc>',
            namespace: EnvelopeXml.namespace,
          );
        }
        b.transport.emit(
          XmppEventKind.payload,
          jid: '$alice/desk',
          id: 'garbage-2',
          text: '<skylar-enc xmlns="urn:skylar:e2ee:0">%%%</skylar-enc>',
          namespace: EnvelopeXml.namespace,
        );
        await until(() async => (await b.messages(alice)).length == 2);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        final list = await b.messages(alice);
        expect(list, hasLength(2), reason: 'the duplicate stanza is dropped');
        for (final m in list) {
          expect(m.undecryptable, isTrue);
          expect(m.text, XmppChatRepository.undecryptableText);
        }

        // The chat still works afterwards.
        await a.repo.sendText(bob, 'fine');
        await until(() async => (await lastIn(b, alice)).text == 'fine');
      },
    );

    test('the same envelope twice is shown once', () async {
      await a.repo.sendText(bob, 'once');
      await until(() async => (await b.messages(alice)).isNotEmpty);
      final s = server.stanzas.first;
      // A re-sent copy with a new stanza id (MAM overlap): the core refuses
      // the duplicate; with the same id the messenger drops it first.
      b.transport.emit(
        XmppEventKind.payload,
        jid: '$alice/desk',
        id: s.id,
        text: s.xml,
        namespace: EnvelopeXml.namespace,
      );
      b.transport.emit(
        XmppEventKind.payload,
        jid: '$alice/desk',
        id: 'other-id',
        text: s.xml,
        namespace: EnvelopeXml.namespace,
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(await b.messages(alice), hasLength(1));
    });

    test('no devices: failed with the reason, nothing in plain text', () async {
      await a.repo.sendText('carol@localhost', 'anyone?');
      final m = (await a.messages('carol@localhost')).single;
      expect(m.status, MessageStatus.failed);
      expect(m.error, contains('no device'));
      expect(server.stanzas, isEmpty);
      expect(a.transport.plain, isEmpty);
    });

    test('a copy from our other device shows as outgoing', () async {
      final laptop = await Device.create(server, dir, alice, 'laptop');
      extra.add(laptop);
      // Sent to our own account (notes to self): the server delivers it to
      // our other devices. Copies of messages to others come as carbons
      // (see the group below).
      await a.repo.sendText(alice, 'note to self');
      await until(() async => (await laptop.messages(alice)).isNotEmpty);
      final copy = (await laptop.messages(alice)).single;
      expect(copy.outgoing, isTrue);
      expect(copy.text, 'note to self');
      // No receipt for our own copy.
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(server.stanzas.where((s) => s.from == alice), hasLength(1));
    });

    test('a changed safety number pauses sending until accepted', () async {
      await a.repo.sendText(bob, 'before');
      await until(() async => (await b.messages(alice)).isNotEmpty);
      await until(
        () async => (await lastIn(a, bob)).status == MessageStatus.delivered,
      );

      // Bob reinstalls: same device id, new keys. His new app writes first.
      b.dispose();
      server.devices.remove(b.transport);
      b = await Device.create(server, dir, bob, 'desk');
      await b.repo.sendText(alice, 'new install');
      await until(
        () async => (await a.chat(bob)).safetyNumberChanged,
        reason: 'banner',
      );
      final placeholder = await lastIn(a, bob);
      expect(placeholder.undecryptable, isTrue);

      // Sending is paused.
      final before = server.stanzas.length;
      await a.repo.sendText(bob, 'paused');
      final paused = await lastIn(a, bob);
      expect(paused.status, MessageStatus.failed);
      expect(paused.error, contains('safety number'));
      expect(server.stanzas.length, before);

      // Accepted: Bob's next message opens, and ours reach his new install.
      await a.repo.acceptSafetyNumberChange(bob);
      expect((await a.chat(bob)).safetyNumberChanged, isFalse);
      await b.repo.sendText(alice, 'again');
      await until(() async => (await lastIn(a, bob)).text == 'again');
      await a.repo.sendText(bob, 'after');
      await until(() async => (await lastIn(b, alice)).text == 'after');
      for (final line in [...a.log, ...b.log]) {
        for (final secret in ['before', 'new install', 'again', 'after']) {
          expect(line, isNot(contains(secret)), reason: 'no content in logs');
        }
      }
    });

    test('call signals travel inside the envelope', () async {
      final laptop = await Device.create(server, dir, bob, 'laptop');
      extra.add(laptop);
      final fromA = EncryptedCallSignalChannel(a.messenger);
      final toB = <IncomingCallSignal>[];
      final atLaptop = <IncomingCallSignal>[];
      final sub = EncryptedCallSignalChannel(b.messenger).signals
          .listen(toB.add);
      final sub2 = EncryptedCallSignalChannel(laptop.messenger).signals
          .listen(atLaptop.add);
      addTearDown(sub.cancel);
      addTearDown(sub2.cancel);

      final invite = CallSignal(
        type: CallSignalType.invite,
        callId: CallSignal.newCallId(),
        video: true,
        at: DateTime.now(),
      ).encode();
      await fromA.send(to: bob, payload: invite);
      final stanza = server.stanzas.single;
      expect(stanza.xml, isNot(contains('call_inv')));
      expect(stanza.storeHint, StoreHint.none);
      expect(stanza.outbox, isFalse);
      expect(stanza.fallbackBody, isNull);

      await until(() => toB.isNotEmpty && atLaptop.isNotEmpty);
      expect(toB.single, (from: alice, payload: invite));
      expect(atLaptop.single, (from: alice, payload: invite));

      // Bob's desk answers and Alice gets the accept. Bob's laptop doesn't
      // (no carbons yet, and signals from our own account are dropped).
      final toA = <IncomingCallSignal>[];
      final sub3 = EncryptedCallSignalChannel(a.messenger).signals
          .listen(toA.add);
      addTearDown(sub3.cancel);
      await EncryptedCallSignalChannel(b.messenger)
          .send(to: alice, payload: '{"t":"call_acc"}');
      await until(() => toA.isNotEmpty);
      expect(toA.single.from, bob);
      expect(atLaptop, hasLength(1));
      // No chat message for either.
      expect(await b.messages(alice), isEmpty);
      expect(await a.messages(bob), isEmpty);
    });
  });

  group('our other devices (carbons) and catch-up', skip: skip, () {
    late FakeServer server;
    late FakeKeyDirectory dir;
    late Device desk;
    late Device laptop;
    late Device b;

    setUp(() async {
      server = FakeServer(carbons: true);
      dir = FakeKeyDirectory();
      desk = await Device.create(server, dir, alice, 'desk');
      laptop = await Device.create(server, dir, alice, 'laptop');
      b = await Device.create(server, dir, bob, 'desk');
    });
    tearDown(() {
      for (final d in [desk, laptop, b]) {
        d.dispose();
      }
    });

    /// What the catch-up after a fresh session hands to [d]: [alice]'s
    /// archive, from the start.
    void catchUp(Device d) {
      for (final e in server.archives[alice] ?? const <XmppEvent>[]) {
        d.transport.add(e);
      }
    }

    test('what our other device sends shows as ours in the chat with the '
        'recipient', () async {
      await desk.repo.sendText(bob, 'sent from the desk');
      await until(() async => (await laptop.messages(bob)).isNotEmpty);
      final copy = (await laptop.messages(bob)).single;
      expect(copy.outgoing, isTrue);
      expect(copy.senderJid, alice);
      expect(copy.text, 'sent from the desk');
      expect(copy.undecryptable, isFalse);
      expect(await laptop.messages(alice), isEmpty, reason: 'not from us');
      expect((await laptop.chat(bob)).unreadCount, 0);

      // Bob's receipt reaches both of our devices; only Bob's counts.
      await until(
        () async =>
            (await desk.messages(bob)).single.status == MessageStatus.delivered,
        reason: 'receipt at the desk',
      );
      await until(
        () async =>
            (await laptop.messages(bob)).single.status ==
            MessageStatus.delivered,
        reason: 'receipt at the laptop',
      );
      // The laptop sent no receipt for our own message.
      expect(server.stanzas.where((s) => s.from == alice), hasLength(1));

      // Bob answers: both of our devices show it as his.
      await b.repo.sendText(alice, 'hello both');
      for (final d in [desk, laptop]) {
        await until(() async => (await d.messages(bob)).length == 2);
        final m = (await d.messages(bob)).last;
        expect(m.outgoing, isFalse);
        expect(m.senderJid, bob);
      }
      // Each of our devices confirms receipt; neither copy of the other's
      // receipt moves anything.
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect((await desk.messages(bob)).first.status, MessageStatus.delivered);

      // The laptop reads it: the desk's unread count clears, Bob's status
      // for our message is untouched by our own read marker.
      expect((await desk.chat(bob)).unreadCount, 1);
      await laptop.repo.markRead(bob);
      await until(
        () async => (await desk.chat(bob)).unreadCount == 0,
        reason: 'read on the laptop',
      );
      expect((await desk.messages(bob)).first.status, MessageStatus.delivered);
      expect((await b.messages(alice)).first.status, isNot(MessageStatus.read));

      // Typing on the laptop is not Bob typing.
      laptop.repo.setTyping(bob, true);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect((await desk.chat(bob)).typing, isFalse);
      await until(() async => (await b.chat(alice)).typing);
    });

    test('our own envelope coming back is ignored, never decrypted', () async {
      await desk.repo.sendText(bob, 'mine');
      await until(() async => (await laptop.messages(bob)).isNotEmpty);
      // The desk's own message, from the archive after a fresh session.
      catchUp(desk);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(await desk.messages(bob), hasLength(1));
      expect(await desk.messages(alice), isEmpty);
      expect(desk.log.where((l) => l.contains('not opened')), isEmpty);
    });

    test('catch-up brings what arrived while offline, once, with no '
        "\"couldn't decrypt\" for what was already read", () async {
      await desk.repo.sendText(bob, 'one');
      await b.repo.sendText(alice, 'two');
      await until(() async => (await laptop.messages(bob)).length == 2);

      // The laptop drops off; the conversation goes on.
      server.devices.remove(laptop.transport);
      await desk.repo.sendText(bob, 'three');
      await b.repo.sendText(alice, 'four');
      await until(() async => (await desk.messages(bob)).length == 4);
      expect(await laptop.messages(bob), hasLength(2));

      // Back with a fresh session: the archive replays everything, twice
      // (an overlap with what arrived live is normal).
      server.devices.add(laptop.transport);
      catchUp(laptop);
      catchUp(laptop);
      await until(() async => (await laptop.messages(bob)).length == 4);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      final list = await laptop.messages(bob);
      expect(list.map((m) => m.text), ['one', 'two', 'three', 'four']);
      expect(list.map((m) => m.outgoing), [true, false, true, false]);
      expect(list.where((m) => m.undecryptable), isEmpty);
      expect(laptop.log.where((l) => l.contains('not opened')), isEmpty);
    });
  });
}
