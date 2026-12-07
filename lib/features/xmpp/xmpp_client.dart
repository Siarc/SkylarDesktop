import '../../src/rust/api/xmpp.dart' as rust;

export '../../src/rust/api/xmpp.dart' show XmppConfig, XmppEvent, XmppEventKind;

/// The XMPP connection as the app sees it. [RustXmppClient] is the real one
/// (tokio-xmpp in rust/skylar_bridge); tests substitute a fake.
abstract interface class XmppClient {
  /// Starts connecting. Call once.
  Stream<rust.XmppEvent> events();

  /// Plain-text chat message. Returns its id; progress arrives as `acked`,
  /// `delivered` and `displayed` events with that id.
  String sendMessage({required String to, required String body});

  /// Call signal (ring, accept, decline, cancel, hang-up). [payload] arrives
  /// unchanged as the `text` of a `callSignal` event. Returns its id.
  String sendCallSignal({required String to, required String payload});

  /// XEP-0085: `composing`, `paused`, `active`, `inactive` or `gone`.
  void sendChatState({required String to, required String state});

  /// XEP-0333 read marker for message [id] and everything before it.
  void sendDisplayed({required String to, required String id});

  /// Server round trip in milliseconds.
  Future<int> ping();

  void close();
}

typedef XmppClientFactory = XmppClient Function(rust.XmppConfig config);

class RustXmppClient implements XmppClient {
  RustXmppClient(rust.XmppConfig config)
    : _session = rust.XmppSession(config: config);

  final rust.XmppSession _session;

  @override
  Stream<rust.XmppEvent> events() => _session.events();

  @override
  String sendMessage({required String to, required String body}) =>
      _session.sendMessage(to: to, body: body);

  @override
  String sendCallSignal({required String to, required String payload}) =>
      _session.sendCallSignal(to: to, payload: payload);

  @override
  void sendChatState({required String to, required String state}) =>
      _session.sendChatState(to: to, state: state);

  @override
  void sendDisplayed({required String to, required String id}) =>
      _session.sendDisplayed(to: to, id: id);

  @override
  Future<int> ping() async => (await _session.ping()).toInt();

  @override
  void close() => _session.close();
}
