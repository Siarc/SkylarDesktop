import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:skylar_desktop/features/account/application/account_controller.dart';
import 'package:skylar_desktop/features/account/data/session_store.dart';
import 'package:skylar_desktop/features/e2ee/data/device_keys.dart';
import 'package:skylar_desktop/features/e2ee/data/e2ee_store.dart';
import 'package:skylar_desktop/features/xmpp/outbox_store.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_client.dart';
import 'package:skylar_desktop/src/rust/api/xmpp.dart' as rust;
import 'package:skylar_desktop/features/xmpp/xmpp_controller.dart';

import 'xmpp_feature_stubs.dart';

const testDeviceId = 'desktop-0123456789ab';
const testJid = '8801712345678@localhost';
const testPhone = '+8801712345678';

DateTime inDays(int days) => DateTime.now().toUtc().add(Duration(days: days));

AccountDevice device(
  String id, {
  String name = 'Laptop',
  String platform = 'macos',
  bool current = false,
  DeviceLocation location = const DeviceLocation(
    kind: DeviceLocationKind.geo,
    city: 'Dhaka',
    country: 'Bangladesh',
    countryCode: 'BD',
  ),
}) => AccountDevice(
  deviceId: id,
  name: name,
  platform: platform,
  os: platform,
  osVersion: '15.1',
  appVersion: '1.0.0',
  createdAt: DateTime.utc(2026, 12, 1),
  lastActiveAt: DateTime.utc(2026, 12, 1, 10),
  location: location,
  current: current,
);

XmppLogin xmppLogin({
  String token = 'xmpp-token-1',
  DateTime? expiresAt,
  String resource = testDeviceId,
}) => XmppLogin(
  jid: testJid,
  token: token,
  expiresAt: expiresAt ?? inDays(30),
  resource: resource,
);

/// A saved session. [legacyDeviceKeys] makes it one saved before the E2ee
/// store owned the keys.
AccountSession savedSession({
  DateTime? sessionExpiresAt,
  XmppLogin? xmpp,
  String token = 'session-1',
  Uint8List? legacyDeviceKeys,
}) => AccountSession(
  deviceId: testDeviceId,
  sessionToken: token,
  sessionExpiresAt: sessionExpiresAt ?? inDays(90),
  jid: testJid,
  phone: testPhone,
  xmpp: xmpp ?? xmppLogin(),
  legacyDeviceKeys: legacyDeviceKeys,
);

/// Records key directory calls.
class FakeKeyDirectory implements KeyDirectory {
  final calls = <String>[];
  final batches = <OneTimeKeyBatch>[];
  Uint8List? bundle;
  Object? failUploads;

  /// What [ownStatus] reports.
  KeyPoolRemaining remaining = const KeyPoolRemaining(
    x25519: 100,
    mlKem768: 100,
  );
  int statusChecks = 0;

  /// Completes [ownStatus] when set (tests hold a refill open).
  Completer<void>? holdStatus;

  @override
  Future<KeyPoolRemaining> publishBundle({
    required String user,
    required String deviceId,
    required Uint8List bundle,
    required DateTime expiresAt,
  }) async {
    calls.add('bundle $user/$deviceId');
    this.bundle = bundle;
    return const KeyPoolRemaining(x25519: 0, mlKem768: 0);
  }

  @override
  Future<KeyPoolRemaining> uploadBatch({
    required String user,
    required String deviceId,
    required OneTimeKeyBatch batch,
  }) async {
    if (failUploads case final error?) throw error;
    calls.add('batch $user/$deviceId ${batch.kind.wireName} ${batch.count}');
    batches.add(batch);
    return const KeyPoolRemaining(x25519: 100, mlKem768: 0);
  }

  @override
  Future<List<String>> deviceIds(String user) async => [testDeviceId];

  @override
  Future<FetchedBundle> fetchBundle({
    required String user,
    required String deviceId,
    bool claim = true,
  }) async => FetchedBundle(
    bundle: bundle ?? Uint8List(0),
    oneTimeX25519: null,
    oneTimeMlKem768: null,
    remaining: const KeyPoolRemaining(x25519: 0, mlKem768: 0),
  );

  @override
  Future<KeyPoolRemaining> ownStatus({
    required String user,
    required String deviceId,
  }) async {
    statusChecks++;
    if (holdStatus case final hold?) await hold.future;
    return remaining;
  }

  @override
  Future<void> deleteDevice({
    required String user,
    required String deviceId,
  }) async => calls.add('delete $user/$deviceId');
}

/// Scripted server.
class FakeAccountApi implements AccountApi {
  final directory = FakeKeyDirectory();
  final calls = <String>[];

  /// Thrown by the next verify (then cleared).
  Object? verifyError;
  Object? requestError;

  /// Session tokens the server refuses.
  final revoked = <String>{};
  List<AccountDevice> devicesList = [
    device(testDeviceId, name: 'This Mac', current: true),
    device('android-1', name: 'Pixel 8', platform: 'android'),
  ];
  int xmppTokens = 1;
  Duration resendIn = const Duration(seconds: 60);

  void _check(String token) {
    if (revoked.contains(token)) {
      throw const UnauthorizedException(message: 'session token unknown');
    }
  }

  @override
  Future<OtpRequested> requestCode(String phone) async {
    calls.add('request $phone');
    if (requestError case final e?) {
      requestError = null;
      throw e;
    }
    return OtpRequested(
      expiresIn: const Duration(minutes: 5),
      resendIn: resendIn,
    );
  }

  @override
  Future<PhoneSignIn> verifyCode({
    required String phone,
    required String code,
    required DeviceInfo device,
  }) async {
    calls.add('verify $phone $code ${device.deviceId}');
    if (verifyError case final e?) {
      verifyError = null;
      throw e;
    }
    return PhoneSignIn(
      sessionToken: 'session-1',
      expiresAt: inDays(90),
      jid: testJid,
      phone: phone,
      newAccount: true,
      device: devicesList.first,
      xmpp: xmppLogin(resource: device.deviceId),
      devices: devicesList,
    );
  }

  @override
  Future<XmppLogin> refreshXmppToken(String sessionToken) async {
    _check(sessionToken);
    calls.add('xmpp-token');
    return xmppLogin(token: 'xmpp-token-${++xmppTokens}');
  }

  @override
  Future<List<AccountDevice>> devices(String sessionToken) async {
    _check(sessionToken);
    calls.add('devices');
    return devicesList;
  }

  @override
  Future<void> removeDevice(String sessionToken, String deviceId) async {
    _check(sessionToken);
    calls.add('remove $deviceId');
    devicesList = [
      for (final d in devicesList)
        if (d.deviceId != deviceId) d,
    ];
    if (deviceId == testDeviceId) revoked.add(sessionToken);
  }

  @override
  Future<CallJoinToken> callToken(String sessionToken, String room) async {
    _check(sessionToken);
    return CallJoinToken(
      token: 'lk',
      url: 'ws://lk',
      identity: '$testJid#00112233',
      room: room,
      expiresAt: inDays(1),
    );
  }

  /// Phone (E.164) → JID of the accounts [lookupContacts] finds.
  final accounts = <String, String>{};

  /// Thrown by the next lookup (then cleared).
  Object? lookupError;

  @override
  Future<List<ContactMatch>> lookupContacts(
    String sessionToken,
    List<String> phones,
  ) async {
    _check(sessionToken);
    calls.add('lookup ${phones.join(',')}');
    if (lookupError case final e?) {
      lookupError = null;
      throw e;
    }
    return [
      for (final p in phones)
        if (accounts[p] case final jid?) ContactMatch(phone: p, jid: jid),
    ];
  }

  @override
  KeyDirectory keyDirectory(String sessionToken) {
    _check(sessionToken);
    return directory;
  }
}

/// DeviceKeys without the Rust core: blobs are small distinct buffers.
class FakeDeviceKeys implements DeviceKeys {
  int _next = 0;
  int _batch = 0;
  int creates = 0;
  bool bundleChangesOnMaintain = false;
  final made = <Uint8List>[];

  Uint8List _blob() {
    final b = Uint8List.fromList([++_next, 1, 2, 3]);
    made.add(b);
    return b;
  }

  @override
  Future<CreatedDeviceKeys> create({
    required String user,
    required String deviceId,
    DateTime? now,
  }) async {
    creates++;
    return CreatedDeviceKeys(
      deviceKeys: _blob(),
      bundle: Uint8List.fromList([0xB0, 0x0D]),
      bundleExpires: inDays(30),
    );
  }

  @override
  Future<DeviceBundle> bundle(Uint8List deviceKeys) async =>
      DeviceBundle(bundle: Uint8List.fromList([0xB1]), expires: inDays(30));

  @override
  Future<NewOneTimeKeys> newOneTimeKeys(
    Uint8List deviceKeys, {
    required OneTimeKeyKind kind,
    required int count,
  }) async => NewOneTimeKeys(
    deviceKeys: _blob(),
    batch: OneTimeKeyBatch(
      batchId: ++_batch,
      kind: kind,
      count: count,
      root: Uint8List(32),
      signature: Uint8List(3309),
      keys: [
        for (var i = 0; i < count; i++)
          OneTimeKeyUpload(
            index: i,
            keyId: 1000 + i,
            key: Uint8List(kind == OneTimeKeyKind.x25519 ? 32 : 1184),
            path: Uint8List(32 * 7),
          ),
      ],
    ),
  );

  @override
  Future<MaintainedDeviceKeys> maintain(
    Uint8List deviceKeys, {
    DateTime? now,
  }) async => bundleChangesOnMaintain
      ? MaintainedDeviceKeys(deviceKeys: _blob(), bundleChanged: true)
      : MaintainedDeviceKeys(deviceKeys: deviceKeys, bundleChanged: false);
}

/// An XMPP client that comes online at once, unless its token is in
/// [rejectedTokens].
class FakeXmppClient with XmppFeatureStubs implements XmppClient {
  FakeXmppClient(this.config, this.rejectedTokens);

  final XmppConfig config;
  final Set<String> rejectedTokens;
  final _events = StreamController<XmppEvent>();
  bool closed = false;

  XmppEvent _event(XmppEventKind kind, {String? jid, String? text}) =>
      XmppEvent(
        kind: kind,
        jid: jid,
        id: null,
        text: text,
        resumed: false,
        available: false,
        namespace: null,
      );

  @override
  Stream<XmppEvent> events() {
    scheduleMicrotask(() {
      if (_events.isClosed) return;
      if (rejectedTokens.contains(config.token)) {
        _events.add(
          _event(XmppEventKind.connectFailed, text: 'not-authorized'),
        );
      } else {
        _events.add(
          _event(
            XmppEventKind.online,
            jid: '${config.jid}/${config.resource ?? 'x'}',
          ),
        );
      }
    });
    return _events.stream;
  }

  @override
  String sendMessage({required String to, required String body}) => 'm1';

  @override
  String sendCallSignal({required String to, required String payload}) => 'c1';

  @override
  void sendChatState({required String to, required String state}) {}

  @override
  void sendDisplayed({required String to, required String id}) {}

  @override
  Future<int> ping() async => 1;

  @override
  String sendPayload({
    required String to,
    required String xml,
    rust.StoreHint storeHint = rust.StoreHint.none,
    bool outbox = true,
    String? fallbackBody,
    String? encryptionName,
  }) => 'p1';

  @override
  void registerPayloadNamespace(String ns) {}

  @override
  void reconnectNow() {}

  @override
  List<rust.OutboxEntry> outbox() => const [];

  @override
  void restoreOutbox(List<rust.OutboxEntry> entries) {}

  @override
  void close() {
    closed = true;
    _events.close();
  }
}

/// Everything the account controller talks to, faked.
class AccountTestRig {
  AccountTestRig({AccountSession? saved, MemoryE2eeStore? e2eeStore})
    : store = MemorySessionStore(deviceId: testDeviceId, session: saved),
      e2eeStore = e2eeStore ?? MemoryE2eeStore();

  final api = FakeAccountApi();
  final keys = FakeDeviceKeys();
  final MemorySessionStore store;
  final MemoryE2eeStore e2eeStore;

  /// Stores [blob] as this device's keys in the E2ee store, as an earlier
  /// sign-in would have.
  Future<void> storeKeys(Uint8List blob) => e2eeStore.save(
    E2eeState(user: testJid, device: testDeviceId, deviceKeys: blob),
  );

  /// The DeviceKeys blob in the E2ee store, or null.
  Future<Uint8List?> storedKeys() async =>
      (await e2eeStore.load(testJid, testDeviceId))?.deviceKeys;
  final rejectedTokens = <String>{};
  final clients = <FakeXmppClient>[];

  List<Override> get overrides => [
    accountApiProvider.overrideWithValue(api),
    sessionStoreProvider.overrideWithValue(store),
    e2eeStoreProvider.overrideWithValue(e2eeStore),
    accountDeviceKeysProvider.overrideWithValue(keys),
    thisDeviceProvider.overrideWithValue(
      (id) => DeviceInfo(
        deviceId: id,
        name: 'This Mac',
        platform: 'macos',
        os: 'macos',
        osVersion: '15.1',
        appVersion: '1.0.0',
      ),
    ),
    xmppServerProvider.overrideWithValue((
      host: '10.0.0.5',
      port: 5222,
      domain: 'localhost',
      plaintext: true,
      directTls: false,
      pins: const <String>[],
    )),
    outboxStoreProvider.overrideWithValue(MemoryOutboxStore()),
    networkChangesProvider.overrideWithValue(const Stream<Object?>.empty()),
    xmppClientFactoryProvider.overrideWithValue((config) {
      final client = FakeXmppClient(config, rejectedTokens);
      clients.add(client);
      return client;
    }),
  ];
}
