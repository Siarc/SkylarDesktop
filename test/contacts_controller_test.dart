import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:skylar_desktop/core/server/server_errors.dart';
import 'package:skylar_desktop/features/chats/application/chat_providers.dart';
import 'package:skylar_desktop/features/chats/domain/models.dart';
import 'package:skylar_desktop/features/contacts/application/contacts_controller.dart';
import 'package:skylar_desktop/features/contacts/application/own_presence.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_client.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_controller.dart';

import 'support/contacts_fakes.dart';

RosterItem rosterItem(
  String jid, {
  String subscription = 'both',
  bool pending = false,
  String? name,
}) => RosterItem(
  jid: jid,
  name: name,
  subscription: subscription,
  pending: pending,
  groups: const [],
  approved: false,
);

class FakePresenceTarget implements PresenceTarget {
  final calls = <String>[];
  @override
  void setPresence(PresenceShow show) => calls.add('presence ${show.name}');
  @override
  void setClientActive(bool active) => calls.add('active $active');
}

void main() {
  late FakeContactsTransport transport;
  late FakeLookup lookup;
  late ProviderContainer container;
  var now = DateTime(2026, 12, 8, 12);

  ContactsState read() => container.read(contactsControllerProvider);
  ContactsController controller() =>
      container.read(contactsControllerProvider.notifier);

  setUp(() {
    now = DateTime(2026, 12, 8, 12);
    transport = FakeContactsTransport();
    lookup = FakeLookup();
    container = ProviderContainer(
      overrides: contactsOverrides(
        transport: transport,
        lookup: lookup,
        clock: () => now,
      ),
    );
    container.listen(contactsControllerProvider, (_, _) {});
  });

  tearDown(() {
    container.dispose();
    transport.close();
  });

  test('disabled without a phone-signed-in account', () {
    final c = ProviderContainer(
      overrides: contactsOverrides(
        transport: transport,
        lookup: lookup,
        account: null,
      ),
    );
    addTearDown(c.dispose);
    expect(c.read(contactsControllerProvider).enabled, isFalse);
    expect(
      () => c.read(contactsControllerProvider.notifier).accept(bobJid),
      throwsStateError,
    );
  });

  test('loads the roster and names contacts from their vCards', () async {
    transport.rosterItems = [
      rosterItem(bobJid),
      rosterItem(carolJid, subscription: 'none', pending: true),
    ];
    transport.vcards[bobJid] = VCard(
      fullName: 'Bob Builder',
      photo: Uint8List.fromList([9, 9]),
      photoType: 'image/jpeg',
    );
    transport.emit(xmppEvent(XmppEventKind.rosterLoaded));
    await pumpEventQueue();

    final state = read();
    expect(state.loaded, isTrue);
    expect(state.contacts.map((c) => c.jid), [carolJid, bobJid]);
    final bob = state.viewOf(bobJid);
    expect(bob.name, 'Bob Builder');
    expect(bob.avatar, [9, 9]);
    expect(bob.waiting, isFalse);
    // No vCard name: the phone number.
    final carol = state.viewOf(carolJid);
    expect(carol.name, '+14155552671');
    expect(carol.waiting, isTrue);
  });

  test('presence per device, and last seen when the last one leaves', () async {
    transport.rosterItems = [rosterItem(bobJid)];
    transport.emit(xmppEvent(XmppEventKind.rosterLoaded));
    transport.emit(
      xmppEvent(XmppEventKind.presence, jid: '$bobJid/phone', available: true),
    );
    transport.emit(
      xmppEvent(
        XmppEventKind.presence,
        jid: '$bobJid/desktop',
        available: true,
        show: 'away',
      ),
    );
    await pumpEventQueue();
    expect(read().viewOf(bobJid).online, isTrue);
    expect(read().viewOf(bobJid).away, isFalse, reason: 'phone is available');

    transport.emit(xmppEvent(XmppEventKind.presence, jid: '$bobJid/phone'));
    await pumpEventQueue();
    expect(read().viewOf(bobJid).online, isTrue);
    expect(read().viewOf(bobJid).away, isTrue);

    now = now.add(const Duration(minutes: 3));
    transport.emit(xmppEvent(XmppEventKind.presence, jid: '$bobJid/desktop'));
    await pumpEventQueue();
    final bob = read().viewOf(bobJid);
    expect(bob.online, isFalse);
    expect(bob.lastSeen, now);
  });

  test('asks the server for last seen of an offline contact', () async {
    transport.rosterItems = [rosterItem(bobJid)];
    transport.lastActivitySeconds[bobJid] = 600;
    transport.emit(xmppEvent(XmppEventKind.rosterLoaded));
    await pumpEventQueue();

    await controller().requestLastSeen(bobJid);
    expect(read().lastSeen[bobJid], now.subtract(const Duration(minutes: 10)));
    // Asked again only after a while.
    await controller().requestLastSeen(bobJid);
    expect(
      transport.calls.where((c) => c == 'lastActivity $bobJid'),
      hasLength(1),
    );
    // Not for someone outside the roster.
    await controller().requestLastSeen(carolJid);
    expect(transport.calls, isNot(contains('lastActivity $carolJid')));
  });

  group('add by phone number', () {
    test('a number on Skylar is added and asked', () async {
      final result = await controller().addByPhone(bobPhone);
      expect(result, isA<ContactAdded>());
      expect((result as ContactAdded).jid, bobJid);
      expect(lookup.calls, [
        [bobPhone],
      ]);
      expect(transport.calls, ['setRosterItem $bobJid', 'subscribe $bobJid']);
    });

    test('a number not on Skylar', () async {
      final result = await controller().addByPhone('+14155550000');
      expect(result, isA<ContactNotOnSkylar>());
      expect(transport.calls, isEmpty);
    });

    test('our own number is not looked up', () async {
      final result = await controller().addByPhone('+8801712345678');
      expect(result, isA<ContactIsSelf>());
      expect(lookup.calls, isEmpty);
    });

    test('rate limiting reaches the caller', () async {
      lookup.error = const RateLimitedException(
        message: 'slow down',
        retryAfter: Duration(seconds: 42),
      );
      await expectLater(
        controller().addByPhone(bobPhone),
        throwsA(
          isA<RateLimitedException>().having(
            (e) => e.retryAfter,
            'retryAfter',
            const Duration(seconds: 42),
          ),
        ),
      );
      expect(transport.calls, isEmpty);
    });
  });

  group('subscription requests', () {
    test('a stranger waits for accept, which subscribes back', () async {
      transport.emit(
        xmppEvent(XmppEventKind.subscriptionRequest, jid: carolJid),
      );
      await pumpEventQueue();
      expect(read().requests.map((r) => r.jid), [carolJid]);

      controller().accept(carolJid);
      expect(transport.calls, ['approve $carolJid', 'subscribe $carolJid']);
      expect(read().requests, isEmpty);
    });

    test('decline denies', () async {
      transport.emit(
        xmppEvent(XmppEventKind.subscriptionRequest, jid: carolJid),
      );
      await pumpEventQueue();
      controller().decline(carolJid);
      expect(transport.calls, ['deny $carolJid']);
      expect(read().requests, isEmpty);
    });

    test('someone we asked is approved at once', () async {
      transport.rosterItems = [rosterItem(bobJid, subscription: 'to')];
      transport.emit(xmppEvent(XmppEventKind.rosterLoaded));
      transport.emit(xmppEvent(XmppEventKind.subscriptionRequest, jid: bobJid));
      await pumpEventQueue();
      expect(transport.calls, ['approve $bobJid']);
      expect(read().requests, isEmpty);
    });

    test('a roster push that lets them see us clears the request', () async {
      transport.emit(
        xmppEvent(XmppEventKind.subscriptionRequest, jid: carolJid),
      );
      transport.emit(
        xmppEvent(
          XmppEventKind.rosterItem,
          jid: carolJid,
          subscription: 'from',
        ),
      );
      await pumpEventQueue();
      expect(read().requests, isEmpty);
      expect(read().roster[carolJid]?.seesUs, isTrue);
    });
  });

  test('roster pushes add, update and remove contacts', () async {
    transport.emit(
      xmppEvent(
        XmppEventKind.rosterItem,
        jid: bobJid,
        subscription: 'none',
        pending: true,
      ),
    );
    await pumpEventQueue();
    expect(read().roster[bobJid]?.pending, isTrue);
    transport.emit(
      xmppEvent(XmppEventKind.rosterItem, jid: bobJid, subscription: 'both'),
    );
    await pumpEventQueue();
    expect(read().roster[bobJid]?.seesThem, isTrue);
    transport.emit(
      xmppEvent(XmppEventKind.rosterItem, jid: bobJid, subscription: 'remove'),
    );
    await pumpEventQueue();
    expect(read().roster, isEmpty);
  });

  test('blocking: the list at sign-in, pushes, block and unblock', () async {
    transport.blockedJids.add(carolJid);
    transport.emit(xmppEvent(XmppEventKind.online, jid: '$selfJid/d'));
    await pumpEventQueue();
    expect(read().blocked, {carolJid});

    await controller().block(bobJid);
    expect(transport.calls, contains('block $bobJid'));
    expect(read().isBlocked(bobJid), isTrue);

    await controller().unblock(bobJid);
    expect(read().isBlocked(bobJid), isFalse);

    transport.emit(xmppEvent(XmppEventKind.blocked, items: [bobJid]));
    await pumpEventQueue();
    expect(read().blocked, {carolJid, bobJid});
    transport.emit(xmppEvent(XmppEventKind.unblocked));
    await pumpEventQueue();
    expect(read().blocked, isEmpty, reason: 'empty items: everyone');
  });

  test('our own profile: loaded at sign-in and saved', () async {
    transport.vcards[null] = const VCard(fullName: 'Me');
    transport.emit(xmppEvent(XmppEventKind.online, jid: '$selfJid/d'));
    await pumpEventQueue();
    expect(read().ownProfile?.name, 'Me');

    await controller().saveOwnProfile(
      name: ' Alice ',
      avatar: tinyBytes(),
      avatarType: 'image/jpeg',
    );
    expect(transport.savedVcard?.fullName, 'Alice');
    expect(transport.savedVcard?.photo, tinyBytes());
    expect(read().ownProfile?.name, 'Alice');
    expect(read().ownProfile?.avatar, tinyBytes());

    // No photo removes it.
    await controller().saveOwnProfile(name: 'Alice');
    expect(transport.savedVcard?.photo, isEmpty);
    expect(read().ownProfile?.avatar, isNull);
  });

  test('a changed avatar is fetched; a removed one is dropped', () async {
    transport.vcards[bobJid] = VCard(
      fullName: 'Bob',
      photo: Uint8List.fromList([1]),
    );
    transport.emit(
      xmppEvent(XmppEventKind.avatarChanged, jid: bobJid, text: 'a' * 40),
    );
    await pumpEventQueue();
    expect(read().profiles[bobJid]?.avatar, [1]);

    transport.emit(
      xmppEvent(XmppEventKind.avatarChanged, jid: bobJid, text: ''),
    );
    await pumpEventQueue();
    expect(read().profiles[bobJid]?.avatar, isNull);
    expect(read().profiles[bobJid]?.name, 'Bob');
  });

  test('chats take title, photo and presence from contacts', () async {
    transport.rosterItems = [rosterItem(bobJid)];
    transport.vcards[bobJid] = VCard(
      fullName: 'Bob',
      photo: Uint8List.fromList([7]),
    );
    transport.emit(xmppEvent(XmppEventKind.rosterLoaded));
    transport.emit(
      xmppEvent(XmppEventKind.presence, jid: '$bobJid/x', available: true),
    );
    await pumpEventQueue();

    const chat = Chat(
      id: bobJid,
      kind: ChatKind.direct,
      title: '8801898765432',
      peer: Contact(jid: bobJid, name: '8801898765432'),
    );
    final decorated = withContactInfo(chat, read());
    expect(decorated.title, 'Bob');
    expect(decorated.peer?.avatar, [7]);
    expect(decorated.peer?.online, isTrue);
    expect(decorated.peer?.blocked, isFalse);
  });

  group('own presence', () {
    late FakePresenceTarget target;
    late ProviderContainer c;

    setUp(() {
      target = FakePresenceTarget();
      c = ProviderContainer(
        overrides: [presenceTargetProvider.overrideWithValue(target)],
      );
      c.listen(ownPresenceProvider, (_, _) {});
    });
    tearDown(() => c.dispose());

    test('away and inactive in the background, back when in front', () {
      final presence = c.read(ownPresenceProvider.notifier);
      expect(c.read(ownPresenceProvider), isTrue);
      presence.setForeground(false);
      expect(c.read(ownPresenceProvider), isFalse);
      expect(target.calls, ['active false', 'presence away']);
      presence.setForeground(true);
      expect(c.read(ownPresenceProvider), isTrue);
      expect(target.calls.skip(2), ['active true', 'presence available']);
      // No change, nothing sent.
      presence.setForeground(true);
      expect(target.calls, hasLength(4));
    });

    testWidgets('idle in front: away, but the client stays active', (
      tester,
    ) async {
      var now = DateTime(2026, 12, 8, 12);
      final idleTarget = FakePresenceTarget();
      final idle = ProviderContainer(
        overrides: [
          presenceTargetProvider.overrideWithValue(idleTarget),
          presenceClockProvider.overrideWithValue(() => now),
          xmppControllerProvider.overrideWith(_OnlineXmppController.new),
        ],
      );
      addTearDown(idle.dispose);
      idle.listen(ownPresenceProvider, (_, _) {});
      idle.read(ownPresenceProvider.notifier).noteInput();

      now = now.add(OwnPresence.idleAfter + const Duration(seconds: 1));
      await tester.pump(OwnPresence.idleAfter + const Duration(seconds: 1));
      expect(idle.read(ownPresenceProvider), isFalse);
      expect(idleTarget.calls, ['presence away'], reason: 'no CSI change');

      // Hidden: now inactive; shown again: active and available.
      idle.read(ownPresenceProvider.notifier).setForeground(false);
      idle.read(ownPresenceProvider.notifier).setForeground(true);
      expect(idleTarget.calls.skip(1), [
        'active false',
        'active true',
        'presence available',
      ]);
    });
  });
}

/// Always online (for the idle timer, which runs only while online).
class _OnlineXmppController extends XmppController {
  @override
  XmppState build() => const XmppOnline(
    account: 'alice@localhost',
    boundJid: 'alice@localhost/d',
  );
}
