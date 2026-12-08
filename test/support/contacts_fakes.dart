import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:skylar_desktop/core/server/server_models.dart';
import 'package:skylar_desktop/features/contacts/application/contacts_controller.dart';
import 'package:skylar_desktop/features/contacts/data/contacts_transport.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_client.dart';

const selfJid = '8801712345678@localhost';
const bobJid = '8801898765432@localhost';
const bobPhone = '+8801898765432';
const carolJid = '14155552671@localhost';

XmppEvent xmppEvent(
  XmppEventKind kind, {
  String? jid,
  String? text,
  bool available = false,
  bool resumed = false,
  String? show,
  String? subscription,
  bool pending = false,
  List<String> items = const [],
}) => XmppEvent(
  kind: kind,
  jid: jid,
  text: text,
  resumed: resumed,
  available: available,
  show_: show,
  subscription: subscription,
  pending: pending,
  items: items,
);

/// A scripted XMPP session for the contacts feature.
class FakeContactsTransport implements ContactsTransport {
  final _events = StreamController<XmppEvent>.broadcast();
  final calls = <String>[];
  List<RosterItem> rosterItems = [];
  final vcards = <String?, VCard>{};
  final blockedJids = <String>[];
  final lastActivitySeconds = <String, int>{};
  VCard? savedVcard;
  int vcardFetches = 0;

  void emit(XmppEvent e) => _events.add(e);

  void close() => _events.close();

  @override
  Stream<XmppEvent> get events => _events.stream;

  @override
  List<RosterItem> roster() => rosterItems;

  @override
  Future<void> setRosterItem(String jid, {String? name}) async =>
      calls.add('setRosterItem $jid');

  @override
  Future<void> removeRosterItem(String jid) async =>
      calls.add('removeRosterItem $jid');

  @override
  void subscribe(String jid) => calls.add('subscribe $jid');

  @override
  void approveSubscription(String jid) => calls.add('approve $jid');

  @override
  void denySubscription(String jid) => calls.add('deny $jid');

  @override
  Future<LastActivity> lastActivity(String jid) async {
    calls.add('lastActivity $jid');
    final s = lastActivitySeconds[jid];
    if (s == null) throw StateError('forbidden');
    return LastActivity(seconds: BigInt.from(s));
  }

  @override
  Future<VCard> getVcard([String? jid]) async {
    vcardFetches++;
    return vcards[jid] ?? const VCard();
  }

  @override
  Future<void> setVcard(VCard card) async {
    calls.add('setVcard ${card.fullName}');
    savedVcard = card;
    vcards[null] = card;
  }

  @override
  Future<List<String>> blocklist() async => List.of(blockedJids);

  @override
  Future<void> block(List<String> jids) async {
    calls.add('block ${jids.join(',')}');
    blockedJids.addAll(jids);
  }

  @override
  Future<void> unblock(List<String> jids) async {
    calls.add('unblock ${jids.join(',')}');
    blockedJids.removeWhere(jids.contains);
  }
}

/// A scripted Skylar server lookup (A8).
class FakeLookup {
  final accounts = <String, String>{bobPhone: bobJid};
  final calls = <List<String>>[];
  Object? error;

  Future<List<ContactMatch>> call(List<String> phones) async {
    calls.add(phones);
    if (error case final e?) {
      error = null;
      throw e;
    }
    return [
      for (final p in phones)
        if (accounts[p] case final jid?) ContactMatch(phone: p, jid: jid),
    ];
  }
}

List<Override> contactsOverrides({
  required FakeContactsTransport transport,
  required FakeLookup lookup,
  String? account = selfJid,
  DateTime Function()? clock,
}) => [
  contactsAccountProvider.overrideWithValue(account),
  contactsTransportProvider.overrideWithValue(transport),
  contactLookupProvider.overrideWithValue(lookup.call),
  if (clock != null) contactsClockProvider.overrideWithValue(clock),
];

Uint8List tinyBytes() => Uint8List.fromList([1, 2, 3]);
