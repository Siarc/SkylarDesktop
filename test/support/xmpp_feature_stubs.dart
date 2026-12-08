import 'package:skylar_desktop/features/xmpp/xmpp_client.dart';

/// In-memory stand-ins for the [XmppClient] calls beyond messaging (roster,
/// presence, profiles, blocking, archive, edits, discovery, upload), shared
/// by the test fakes. Every call is recorded in [featureCalls].
mixin XmppFeatureStubs {
  final featureCalls = <String>[];
  List<RosterItem> rosterItems = [];
  final blocked = <String>[];
  VCard vcard = const VCard();
  bool? clientActive;
  int _ids = 0;

  String _id(String what) {
    featureCalls.add(what);
    return '$what-${++_ids}';
  }

  List<RosterItem> roster() => rosterItems;

  Future<void> setRosterItem(
    String jid, {
    String? name,
    List<String> groups = const [],
  }) async {
    featureCalls.add('setRosterItem $jid');
    rosterItems = [
      ...rosterItems.where((i) => i.jid != jid),
      RosterItem(
        jid: jid,
        name: name,
        subscription: 'none',
        pending: false,
        groups: groups,
        approved: false,
      ),
    ];
  }

  Future<void> removeRosterItem(String jid) async {
    featureCalls.add('removeRosterItem $jid');
    rosterItems = rosterItems.where((i) => i.jid != jid).toList();
  }

  void subscribe(String jid) => featureCalls.add('subscribe $jid');

  void unsubscribe(String jid) => featureCalls.add('unsubscribe $jid');

  void approveSubscription(String jid) => featureCalls.add('approve $jid');

  void denySubscription(String jid) => featureCalls.add('deny $jid');

  void setPresence(PresenceShow show, {String? status, int priority = 0}) =>
      featureCalls.add('presence ${show.name} $status $priority');

  void setClientActive(bool active) {
    featureCalls.add('clientActive $active');
    clientActive = active;
  }

  Future<LastActivity> lastActivity(String jid) async =>
      LastActivity(seconds: BigInt.zero);

  Future<VCard> getVcard([String? jid]) async => vcard;

  Future<void> setVcard(VCard card) async => vcard = card;

  Future<List<String>> blocklist() async => List.of(blocked);

  Future<void> block(List<String> jids) async => blocked.addAll(jids);

  Future<void> unblock(List<String> jids) async =>
      jids.isEmpty ? blocked.clear() : blocked.removeWhere(jids.contains);

  Future<MamPage> mamQuery(MamQuery query) async =>
      const MamPage(queryId: 'q', complete: true, messages: []);

  Future<MamPage> catchUp({String? afterId, int limit = 0}) async =>
      const MamPage(queryId: 'q', complete: true, messages: []);

  String sendCorrection({
    required String to,
    required String replaces,
    required String body,
  }) => _id('correction');

  String sendRetraction({required String to, required String target}) =>
      _id('retraction');

  String sendReply({
    required String to,
    required String body,
    required String replyTo,
    String? replyToJid,
  }) => _id('reply');

  String sendReaction({
    required String to,
    required String target,
    required List<String> emojis,
  }) => _id('reaction');

  Future<DiscoInfo> discoInfo({String? jid, String? node}) async =>
      const DiscoInfo(identities: [], features: [], extensions: []);

  Future<List<DiscoItem>> discoItems({String? jid, String? node}) async =>
      const [];

  Future<UploadService?> uploadService() async => null;

  Future<UploadSlot> requestUploadSlot({
    required String filename,
    required int size,
    String? contentType,
  }) async => throw StateError('no upload service');
}
