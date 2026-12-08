import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:skylar_desktop/features/chats/data/xmpp_chat_repository.dart';
import 'package:skylar_desktop/features/chats/domain/models.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_client.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_controller.dart';

class FakeTransport implements XmppChatTransport {
  final controller = StreamController<XmppEvent>.broadcast();
  final sent = <(String to, String body)>[];
  final states = <(String to, String state)>[];
  final displayed = <(String to, String id)>[];

  void emit(XmppEventKind kind, {String? jid, String? id, String? text}) =>
      controller.add(
        XmppEvent(
          kind: kind,
          jid: jid,
          id: id,
          text: text,
          resumed: false,
          available: kind == XmppEventKind.presence,
          namespace: null,
        ),
      );

  @override
  Stream<XmppEvent> get events => controller.stream;

  @override
  String sendChatMessage({required String to, required String body}) {
    sent.add((to, body));
    return 'm${sent.length}';
  }

  @override
  void sendChatState({required String to, required String state}) =>
      states.add((to, state));

  @override
  void sendDisplayed({required String to, required String id}) =>
      displayed.add((to, id));

  /// Corrections, retractions, replies and reactions, as `kind to …`.
  final actions = <String>[];

  @override
  String sendCorrection({
    required String to,
    required String replaces,
    required String body,
  }) {
    actions.add('correction $to $replaces $body');
    return 'c${actions.length}';
  }

  @override
  String sendRetraction({required String to, required String target}) {
    actions.add('retraction $to $target');
    return 'r${actions.length}';
  }

  @override
  String sendReply({
    required String to,
    required String body,
    required String replyTo,
    String? replyToJid,
  }) {
    sent.add((to, body));
    actions.add('reply $to $replyTo $replyToJid');
    return 'm${sent.length}';
  }

  @override
  String sendReaction({
    required String to,
    required String target,
    required List<String> emojis,
  }) {
    actions.add('reaction $to $target ${emojis.join(',')}');
    return 'x${actions.length}';
  }
}

void main() {
  late FakeTransport transport;
  late XmppChatRepository repo;

  setUp(() {
    transport = FakeTransport();
    repo = XmppChatRepository(
      transport: transport,
      selfJid: 'alice@localhost',
      contacts: const ['alice@localhost', 'bob@localhost', 'tonmoy@localhost'],
    );
  });
  tearDown(() => repo.dispose());

  Future<void> tick() => Future<void>.delayed(Duration.zero);

  test('lists the dev contacts except ourselves', () async {
    final chats = await repo.watchChats().first;
    expect(chats.map((c) => c.id), ['bob@localhost', 'tonmoy@localhost']);
    expect(chats.first.title, 'Bob');
  });

  test('outgoing ticks follow ack, receipt and read marker', () async {
    await repo.sendText('bob@localhost', ' hello ');
    expect(transport.sent, [('bob@localhost', 'hello')]);
    Future<MessageStatus> status() async =>
        (await repo.watchMessages('bob@localhost').first).single.status;

    expect(await status(), MessageStatus.sending);
    transport.emit(XmppEventKind.delivered, jid: 'bob@localhost/x', id: 'm1');
    await tick();
    expect(await status(), MessageStatus.delivered);
    // A late server ack must not move it backwards.
    transport.emit(XmppEventKind.acked, id: 'm1');
    await tick();
    expect(await status(), MessageStatus.delivered);
    transport.emit(XmppEventKind.displayed, jid: 'bob@localhost/x', id: 'm1');
    await tick();
    expect(await status(), MessageStatus.read);
  });

  test(
    'incoming message: typing clears, unread counts, read marker sent',
    () async {
      transport.emit(
        XmppEventKind.chatState,
        jid: 'bob@localhost/x',
        text: 'composing',
      );
      await tick();
      var bob = (await repo.watchChats().first).firstWhere(
        (c) => c.id == 'bob@localhost',
      );
      expect(bob.typing, isTrue);

      transport.emit(
        XmppEventKind.message,
        jid: 'bob@localhost/x',
        id: 'b1',
        text: 'hi alice',
      );
      await tick();
      bob = (await repo.watchChats().first).first;
      expect(bob.id, 'bob@localhost');
      expect(bob.typing, isFalse);
      expect(bob.unreadCount, 1);
      expect(bob.lastMessage?.text, 'hi alice');

      await repo.markRead('bob@localhost');
      expect(transport.displayed, [('bob@localhost', 'b1')]);
      await repo.markRead('bob@localhost');
      expect(
        transport.displayed,
        hasLength(1),
        reason: 'sent once per message',
      );
    },
  );

  test('a stranger writing creates a chat', () async {
    transport.emit(
      XmppEventKind.message,
      jid: 'carol@localhost/r',
      id: 'c1',
      text: 'hey',
    );
    await tick();
    final chats = await repo.watchChats().first;
    expect(chats.first.id, 'carol@localhost');
    expect(chats.first.title, 'Carol');
  });

  test('our typing state is sent once per change', () {
    repo.setTyping('bob@localhost', true);
    repo.setTyping('bob@localhost', true);
    repo.setTyping('bob@localhost', false);
    expect(transport.states, [
      ('bob@localhost', 'composing'),
      ('bob@localhost', 'paused'),
    ]);
  });

  test('a read marker never turns a failed message into read', () async {
    await repo.sendText('bob@localhost', 'first');
    await repo.sendText('bob@localhost', 'second');
    transport.emit(XmppEventKind.sendFailed, id: 'm1');
    await tick();
    transport.emit(XmppEventKind.displayed, jid: 'bob@localhost/x', id: 'm2');
    await tick();
    final msgs = await repo.watchMessages('bob@localhost').first;
    expect(msgs[0].status, MessageStatus.failed);
    expect(msgs[1].status, MessageStatus.read);
  });

  test('only the recipient can confirm delivery', () async {
    await repo.sendText('bob@localhost', 'hi');
    transport.emit(
      XmppEventKind.delivered,
      jid: 'tonmoy@localhost/x',
      id: 'm1',
    );
    await tick();
    var msgs = await repo.watchMessages('bob@localhost').first;
    expect(msgs.single.status, MessageStatus.sending);
    transport.emit(XmppEventKind.delivered, jid: 'bob@localhost/x', id: 'm1');
    await tick();
    msgs = await repo.watchMessages('bob@localhost').first;
    expect(msgs.single.status, MessageStatus.delivered);
  });

  test('a re-sent message with the same id is shown once', () async {
    for (var i = 0; i < 2; i++) {
      transport.emit(
        XmppEventKind.message,
        jid: 'bob@localhost/x',
        id: 'b1',
        text: 'once',
      );
    }
    transport.emit(
      XmppEventKind.message,
      jid: 'tonmoy@localhost/x',
      id: 'b1',
      text: 'same id, other chat',
    );
    await tick();
    expect(await repo.watchMessages('bob@localhost').first, hasLength(1));
    expect(await repo.watchMessages('tonmoy@localhost').first, hasLength(1));
    final bob = (await repo.watchChats().first).firstWhere(
      (c) => c.id == 'bob@localhost',
    );
    expect(bob.unreadCount, 1);
  });

  test('the developer sign-in is plain text, and labelled so', () async {
    expect(repo.encrypted, isFalse);
    final chats = await repo.watchChats().first;
    expect(chats.every((c) => c.encrypted == false), isTrue);
    await repo.acceptSafetyNumberChange('bob@localhost'); // nothing to do
    expect(
      (await repo.watchChats().first).any((c) => c.safetyNumberChanged),
      isFalse,
    );
  });

  test('messages from a blocked contact are dropped', () async {
    final blocked = <String>{'bob@localhost'};
    final t = FakeTransport();
    final r = XmppChatRepository(
      transport: t,
      selfJid: 'alice@localhost',
      isBlocked: blocked.contains,
    );
    addTearDown(r.dispose);
    t.emit(XmppEventKind.message, jid: 'bob@localhost/x', id: 'b1', text: 'x');
    t.emit(
      XmppEventKind.message,
      jid: 'tonmoy@localhost/x',
      id: 't1',
      text: 'hi',
    );
    await tick();
    expect(await r.watchMessages('bob@localhost').first, isEmpty);
    expect(await r.watchMessages('tonmoy@localhost').first, hasLength(1));
  });
}
