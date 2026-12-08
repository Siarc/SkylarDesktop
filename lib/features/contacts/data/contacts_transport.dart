import '../../xmpp/xmpp_client.dart';
import '../../xmpp/xmpp_controller.dart';

/// What the contacts feature needs from the XMPP connection: roster and
/// subscriptions, last activity, vCards and the blocklist. Calls throw a
/// [StateError] when not connected.
abstract interface class ContactsTransport {
  /// Every event of the current session (replayed to a new listener), then
  /// live ones.
  Stream<XmppEvent> get events;

  /// The roster as last fetched and updated by pushes.
  List<RosterItem> roster();

  Future<void> setRosterItem(String jid, {String? name});

  Future<void> removeRosterItem(String jid);

  void subscribe(String jid);

  void approveSubscription(String jid);

  void denySubscription(String jid);

  Future<LastActivity> lastActivity(String jid);

  /// [jid]'s vCard, or ours when null.
  Future<VCard> getVcard([String? jid]);

  Future<void> setVcard(VCard card);

  Future<List<String>> blocklist();

  Future<void> block(List<String> jids);

  Future<void> unblock(List<String> jids);
}

/// [ContactsTransport] over the app's [XmppController].
class XmppContactsTransport implements ContactsTransport {
  const XmppContactsTransport(this._xmpp);

  final XmppController _xmpp;

  @override
  Stream<XmppEvent> get events => _xmpp.events;

  @override
  List<RosterItem> roster() => _xmpp.roster();

  @override
  Future<void> setRosterItem(String jid, {String? name}) =>
      _xmpp.setRosterItem(jid, name: name);

  @override
  Future<void> removeRosterItem(String jid) => _xmpp.removeRosterItem(jid);

  @override
  void subscribe(String jid) => _xmpp.subscribe(jid);

  @override
  void approveSubscription(String jid) => _xmpp.approveSubscription(jid);

  @override
  void denySubscription(String jid) => _xmpp.denySubscription(jid);

  @override
  Future<LastActivity> lastActivity(String jid) => _xmpp.lastActivity(jid);

  @override
  Future<VCard> getVcard([String? jid]) => _xmpp.getVcard(jid);

  @override
  Future<void> setVcard(VCard card) => _xmpp.setVcard(card);

  @override
  Future<List<String>> blocklist() => _xmpp.blocklist();

  @override
  Future<void> block(List<String> jids) => _xmpp.block(jids);

  @override
  Future<void> unblock(List<String> jids) => _xmpp.unblock(jids);
}
