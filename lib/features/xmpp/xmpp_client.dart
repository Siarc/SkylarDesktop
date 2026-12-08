import '../../src/rust/api/xmpp.dart' as rust;

export '../../src/rust/api/xmpp.dart'
    show
        OutboxEntry,
        PayloadOptions,
        StoreHint,
        XmppConfig,
        XmppEvent,
        XmppEventKind;

/// The XMPP connection as the app sees it. [RustXmppClient] is the real one
/// (skylar-xmpp-core through rust/skylar_bridge); tests substitute a fake.
abstract interface class XmppClient {
  /// Starts connecting. Call once.
  Stream<rust.XmppEvent> events();

  /// Plain-text chat message. Returns its id; progress arrives as `acked`,
  /// `delivered` and `displayed` events with that id. It stays in the
  /// outbox until the server acks it.
  String sendMessage({required String to, required String body});

  /// Custom payload: [xml] is one element in the app's own namespace, sent
  /// in a message to a bare or full JID. Returns the message id. Throws
  /// when the XML is invalid or uses a namespace the core manages.
  ///
  /// [fallbackBody] adds a fixed plain `<body>` for other clients (it must
  /// say nothing about the content); [encryptionName] adds the XEP-0380
  /// `<encryption>` element naming the payload's namespace. Without them
  /// the message is body-less.
  String sendPayload({
    required String to,
    required String xml,
    rust.StoreHint storeHint = rust.StoreHint.none,
    bool outbox = true,
    String? fallbackBody,
    String? encryptionName,
  });

  /// Delivers payloads in [ns] as `payload` events from now on.
  void registerPayloadNamespace(String ns);

  /// Call signal (ring, accept, decline, cancel, hang-up). [payload] arrives
  /// unchanged as the `text` of a `callSignal` event. Returns its id.
  String sendCallSignal({required String to, required String payload});

  /// XEP-0085: `composing`, `paused`, `active`, `inactive` or `gone`.
  void sendChatState({required String to, required String state});

  /// XEP-0333 read marker for message [id] and everything before it.
  void sendDisplayed({required String to, required String id});

  /// Server round trip in milliseconds.
  Future<int> ping();

  /// The OS reported a network change: retry at once when offline, or check
  /// the link and reconnect if it is dead.
  void reconnectNow();

  /// Unacked outgoing messages (changes arrive as `outboxChanged`).
  List<rust.OutboxEntry> outbox();

  /// Unacked messages from a previous run; call before [events].
  void restoreOutbox(List<rust.OutboxEntry> entries);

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
  String sendPayload({
    required String to,
    required String xml,
    rust.StoreHint storeHint = rust.StoreHint.none,
    bool outbox = true,
    String? fallbackBody,
    String? encryptionName,
  }) => _session.sendPayload(
    to: to,
    xml: xml,
    options: rust.PayloadOptions(
      storeHint: storeHint,
      outbox: outbox,
      fallbackBody: fallbackBody,
      encryptionName: encryptionName,
    ),
  );

  @override
  void registerPayloadNamespace(String ns) =>
      _session.registerPayloadNamespace(ns: ns);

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
  void reconnectNow() => _session.reconnectNow();

  @override
  List<rust.OutboxEntry> outbox() => _session.outbox();

  @override
  void restoreOutbox(List<rust.OutboxEntry> entries) =>
      _session.restoreOutbox(entries: entries);

  @override
  void close() => _session.close();
}
