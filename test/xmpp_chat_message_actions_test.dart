// Edits, deletions, replies and reactions in the plain-text developer
// sign-in (XEP-0308, 0424, 0461, 0444 through the core's events).

import 'package:flutter_test/flutter_test.dart';
import 'package:skylar_desktop/features/chats/data/xmpp_chat_repository.dart';
import 'package:skylar_desktop/features/chats/domain/models.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_client.dart';

import 'xmpp_chat_repository_test.dart' show FakeTransport;

const bob = 'bob@localhost';
const tonmoy = 'tonmoy@localhost';

void main() {
  late FakeTransport transport;
  late XmppChatRepository repo;

  setUp(() {
    transport = FakeTransport();
    repo = XmppChatRepository(
      transport: transport,
      selfJid: 'alice@localhost',
      contacts: const [bob, tonmoy],
    );
  });
  tearDown(() => repo.dispose());

  Future<void> tick() => Future<void>.delayed(Duration.zero);
  Future<List<Message>> messages([String chat = bob]) =>
      repo.watchMessages(chat).first;

  void emit(
    XmppEventKind kind, {
    String jid = '$bob/phone',
    String? id,
    String? text,
    String? refId,
    List<String> items = const [],
    bool outgoing = false,
    String? to,
  }) => transport.controller.add(
    XmppEvent(
      kind: kind,
      jid: jid,
      id: id,
      text: text,
      resumed: false,
      available: false,
      refId: refId,
      items: items,
      outgoing: outgoing,
      to: to,
    ),
  );

  test('editing our message sends a correction and marks it edited', () async {
    await repo.sendText(bob, 'helo');
    await repo.editMessage(bob, 'm1', ' hello ');
    expect(transport.actions, ['correction $bob m1 hello']);
    final m = (await messages()).single;
    expect((m.text, m.edited), ('hello', true));

    // Not ours, unknown, or unchanged: nothing is sent.
    emit(XmppEventKind.message, id: 'b1', text: 'from bob');
    await tick();
    await repo.editMessage(bob, 'b1', 'hijack');
    await repo.editMessage(bob, 'nope', 'x');
    await repo.editMessage(bob, 'm1', 'hello');
    expect(transport.actions, hasLength(1));
    expect((await messages()).last.text, 'from bob');
  });

  test('only the sender can correct a message', () async {
    emit(XmppEventKind.message, id: 'b1', text: 'teh');
    await tick();
    await repo.sendText(bob, 'mine');
    // Tonmoy can't edit Bob's message, and Bob can't edit ours.
    emit(
      XmppEventKind.correction,
      jid: '$tonmoy/x',
      id: 'c0',
      refId: 'b1',
      text: 'forged',
    );
    emit(XmppEventKind.correction, id: 'c1', refId: 'm1', text: 'forged');
    emit(XmppEventKind.correction, id: 'c2', refId: 'zz', text: 'unknown');
    await tick();
    var list = await messages();
    expect(list.map((m) => m.text), ['teh', 'mine']);
    expect(list.any((m) => m.edited), isFalse);

    emit(XmppEventKind.correction, id: 'c3', refId: 'b1', text: 'the');
    await tick();
    list = await messages();
    expect((list.first.text, list.first.edited), ('the', true));
  });

  test('delete for everyone: a retraction from the sender only', () async {
    await repo.sendText(bob, 'oops');
    await repo.deleteForEveryone(bob, 'm1');
    expect(transport.actions, ['retraction $bob m1']);
    var m = (await messages()).single;
    expect((m.deleted, m.text), (true, ''));
    // Deleting it again, or someone else's message, sends nothing.
    await repo.deleteForEveryone(bob, 'm1');
    emit(XmppEventKind.message, id: 'b1', text: 'secret');
    await tick();
    await repo.deleteForEveryone(bob, 'b1');
    expect(transport.actions, hasLength(1));

    // Bob retracts his own; a retraction of ours by Bob is ignored.
    await repo.sendText(bob, 'keep');
    emit(XmppEventKind.retraction, id: 'r1', refId: 'm2');
    emit(XmppEventKind.retraction, id: 'r2', refId: 'b1');
    await tick();
    final list = await messages();
    m = list.firstWhere((x) => x.id == 'b1');
    expect((m.deleted, m.text), (true, ''));
    expect(list.firstWhere((x) => x.id == 'm2').deleted, isFalse);
    final chat = (await repo.watchChats().first).firstWhere((c) => c.id == bob);
    expect(chat.lastMessage?.id, 'm2');
  });

  test('a deleted message takes no edits or reactions', () async {
    emit(XmppEventKind.message, id: 'b1', text: 'hi');
    emit(XmppEventKind.retraction, id: 'r1', refId: 'b1');
    emit(XmppEventKind.correction, id: 'c1', refId: 'b1', text: 'back');
    emit(XmppEventKind.reaction, id: 'x1', refId: 'b1', items: ['👍']);
    await tick();
    await repo.toggleReaction(bob, 'b1', '❤️');
    final m = (await messages()).single;
    expect((m.deleted, m.text), (true, ''));
    expect(m.reactions, isEmpty);
    expect(m.myReactions, isEmpty);
    expect(transport.actions, isEmpty);
  });

  test('delete for me hides the message, also when it arrives again', () async {
    emit(XmppEventKind.message, id: 'b1', text: 'first');
    emit(XmppEventKind.message, id: 'b2', text: 'second');
    await tick();
    repo.deleteForMe(bob, 'b2');
    expect((await messages()).map((m) => m.id), ['b1']);
    var chat = (await repo.watchChats().first).firstWhere((c) => c.id == bob);
    expect(chat.lastMessage?.id, 'b1');
    emit(XmppEventKind.message, id: 'b2', text: 'second');
    await tick();
    expect((await messages()).map((m) => m.id), ['b1']);
    expect(transport.actions, isEmpty, reason: 'local only');
    repo.deleteForMe(bob, 'b1');
    chat = (await repo.watchChats().first).firstWhere((c) => c.id == bob);
    expect(chat.lastMessage, isNull);
  });

  test('replies carry the original id both ways', () async {
    emit(XmppEventKind.message, id: 'b1', text: 'lunch?');
    await tick();
    await repo.sendText(bob, 'yes', replyTo: 'b1');
    expect(transport.actions, ['reply $bob b1 $bob']);
    expect(transport.sent.last, (bob, 'yes'));
    var list = await messages();
    expect((list.last.text, list.last.replyTo), ('yes', 'b1'));

    emit(XmppEventKind.message, id: 'b2', text: 'great', refId: 'm1');
    await tick();
    list = await messages();
    expect(list.last.replyTo, 'm1');
  });

  test('reactions: one set per sender, toggling our own', () async {
    emit(XmppEventKind.message, id: 'b1', text: 'news');
    await tick();
    await repo.toggleReaction(bob, 'b1', '👍');
    await repo.toggleReaction(bob, 'b1', '❤️');
    await repo.toggleReaction(bob, 'b1', '👍');
    expect(transport.actions, [
      'reaction $bob b1 👍',
      'reaction $bob b1 👍,❤️',
      'reaction $bob b1 ❤️',
    ]);
    expect((await messages()).single.myReactions, ['❤️']);

    emit(XmppEventKind.reaction, id: 'x1', refId: 'b1', items: ['😂', '❤️']);
    await tick();
    var m = (await messages()).single;
    expect(m.reactions, {
      bob: ['😂', '❤️'],
    });
    expect(m.reactionCounts, const [
      ReactionCount('❤️', 2, mine: true),
      ReactionCount('😂', 1),
    ]);
    // The latest set replaces the earlier one; empty removes.
    emit(XmppEventKind.reaction, id: 'x2', refId: 'b1', items: ['😮']);
    await tick();
    expect((await messages()).single.reactions[bob], ['😮']);
    emit(XmppEventKind.reaction, id: 'x3', refId: 'b1');
    await tick();
    m = (await messages()).single;
    expect(m.reactions, isEmpty);
    // To an unknown message: ignored.
    emit(XmppEventKind.reaction, id: 'x4', refId: 'zz', items: ['👍']);
    await tick();
    expect((await messages()).single.reactions, isEmpty);
  });

  test('our own actions from another device apply to the chat they '
      'went to', () async {
    await repo.sendText(bob, 'draft');
    emit(
      XmppEventKind.correction,
      jid: 'alice@localhost/phone',
      to: bob,
      outgoing: true,
      refId: 'm1',
      text: 'final',
    );
    emit(
      XmppEventKind.reaction,
      jid: 'alice@localhost/phone',
      to: bob,
      outgoing: true,
      refId: 'm1',
      items: ['🙏'],
    );
    await tick();
    final m = (await messages()).single;
    expect((m.text, m.edited), ('final', true));
    expect(m.myReactions, ['🙏']);
  });

  test('a blocked contact cannot react', () async {
    final blocked = <String>{};
    final t = FakeTransport();
    final r = XmppChatRepository(
      transport: t,
      selfJid: 'alice@localhost',
      isBlocked: blocked.contains,
    );
    addTearDown(r.dispose);
    t.emit(XmppEventKind.message, jid: '$bob/x', id: 'b1', text: 'x');
    await tick();
    blocked.add(bob);
    t.controller.add(
      const XmppEvent(
        kind: XmppEventKind.reaction,
        jid: '$bob/x',
        resumed: false,
        available: false,
        refId: 'b1',
        items: ['👎'],
      ),
    );
    await tick();
    expect((await r.watchMessages(bob).first).single.reactions, isEmpty);
  });
}
