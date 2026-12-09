import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../../../src/rust/api/e2ee.dart' as rust;
import '../../../src/rust/api/e2ee.dart' show E2eeError, E2eeErrorKind;
import '../data/device_keys.dart';
import '../data/e2ee_store.dart';
import '../data/envelope_xml.dart';
import '../data/peer_key_source.dart';
import '../domain/e2ee_content.dart';

export '../data/peer_key_source.dart' show DeviceAddress;

/// Why an end-to-end operation failed.
enum E2eeFailure {
  /// No device keys yet ([E2eeService.createDeviceKeys] or
  /// [E2eeService.adoptDeviceKeys] first).
  notReady,

  /// The envelope has nothing for this device (it wasn't a recipient, or
  /// the sender doesn't know this device yet).
  notForThisDevice,

  /// Already received: drop it without showing anything.
  duplicate,

  /// Tampered, forged, or the sessions are out of step. The next message to
  /// that device starts a new session.
  undecryptable,

  /// No session with the sending device. The next message to it starts one.
  noSession,

  /// The peer device's key changed; see [E2eeService.trustNewIdentity].
  safetyNumberChanged,

  /// The peer has no device that can receive (none in the key directory, or
  /// all refused).
  noRecipients,

  /// The stanza's sender is not the envelope's (sender) account.
  wrongSender,

  /// The envelope was addressed to another conversation than the one it
  /// arrived in (a direct message claiming a room, or a room message
  /// claiming another room or a direct chat). Dropped.
  wrongConversation,

  /// The content was not valid, or too large to send.
  badContent,

  /// Anything else (a bad blob, an unexpected core error).
  failed,
}

class E2eeException implements Exception {
  const E2eeException(this.failure, this.message, {this.device});

  final E2eeFailure failure;

  /// Short description, never content or keys.
  final String message;

  /// The peer device it concerns, when there is one.
  final DeviceAddress? device;

  @override
  String toString() =>
      'E2eeException(${failure.name}${device == null ? '' : ', $device'}): '
      '$message';
}

/// An encrypted message, ready for the transport.
class EncryptedMessage {
  const EncryptedMessage({
    required this.to,
    required this.envelope,
    required this.recipients,
    this.safetyNumberChanged = const [],
    this.unavailable = const [],
  });

  /// The bare JID to address the stanza to.
  final String to;

  /// The envelope bytes.
  final Uint8List envelope;

  /// Every device that can read it (the peer's and this account's others).
  final List<DeviceAddress> recipients;

  /// Devices left out because their key changed (warn the user).
  final List<DeviceAddress> safetyNumberChanged;

  /// Devices left out because their keys couldn't be fetched or checked.
  final List<DeviceAddress> unavailable;

  /// The envelope as the `<skylar-enc>` element's text.
  String get base64 => base64Encode(envelope);

  /// The whole `<skylar-enc>` element.
  String get xml => EnvelopeXml.toXml(envelope);
}

/// A decrypted message.
class DecryptedMessage {
  const DecryptedMessage({
    required this.content,
    required this.sender,
    required this.conversation,
    required this.chatJid,
    required this.outgoing,
    required this.newSession,
    this.group = false,
  });

  final E2eeContent content;

  /// The device that sent it (authenticated).
  final DeviceAddress sender;

  /// The bare JID the sender addressed it to (authenticated).
  final String conversation;

  /// The chat it belongs to: the peer for 1:1 messages (also when this
  /// account's other device sent it), the room for group messages.
  final String chatJid;

  /// Sent by another device of this account.
  final bool outgoing;

  /// It started a new session with [sender].
  final bool newSession;

  /// It arrived as a group chat message ([chatJid] is the room).
  final bool group;
}

/// End-to-end encryption for one account on this device: keeps the device
/// keys, a session record per peer device and the pinned signing keys, and
/// encrypts and decrypts envelopes through the Rust core
/// (docs/E2EE_ENVELOPE.md).
///
/// It is the single owner of the DeviceKeys blob: everything that changes
/// it (one-time key batches, rotation) goes through [updateDeviceKeys], so
/// incoming session starts and new batches never overwrite each other.
/// Calls run one at a time. State is saved to the [E2eeStore] after every
/// change, before a result is returned.
class E2eeService {
  E2eeService({
    required this.ownUser,
    required this.ownDevice,
    required this._keys,
    required this._store,
    DateTime Function()? clock,
    this.deviceListTtl = const Duration(minutes: 5),
  }) : _clock = clock ?? DateTime.now;

  /// This account's bare JID and this device's id.
  final String ownUser;
  final String ownDevice;

  /// How long a fetched device list is reused.
  final Duration deviceListTtl;

  final PeerKeySource _keys;
  final E2eeStore _store;
  final DateTime Function() _clock;
  final _deviceLists = <String, (DateTime, List<String>)>{};

  /// Devices whose sessions are out of step: the next message starts anew.
  final _stale = <DeviceAddress>{};

  E2eeState? _state;
  Future<void> _queue = Future.value();
  final _oneTimeKeysUsed = StreamController<void>.broadcast();

  /// Fires after a decrypt that started a session and so used up this
  /// device's one-time keys (the new blob is already stored). The key
  /// maintenance refills the server's pools when they run low.
  Stream<void> get oneTimeKeysUsed => _oneTimeKeysUsed.stream;

  DeviceAddress get self => DeviceAddress(ownUser, ownDevice);

  BigInt get _now =>
      BigInt.from(_clock().toUtc().millisecondsSinceEpoch ~/ 1000);

  /// Runs [action] after every earlier call has finished.
  Future<T> _serial<T>(Future<T> Function() action) {
    final result = _queue.then((_) => action());
    _queue = result.then((_) {}, onError: (_) {});
    return result;
  }

  Future<E2eeState> _loaded() async => _state ??=
      await _store.load(ownUser, ownDevice) ??
      E2eeState(user: ownUser, device: ownDevice);

  Future<Uint8List> _deviceKeys() async {
    final keys = (await _loaded()).deviceKeys;
    if (keys == null) {
      throw const E2eeException(E2eeFailure.notReady, 'no device keys yet');
    }
    return keys;
  }

  Future<void> _save() => _store.save(_state!);

  /// Loads the stored state. Optional: every call loads it on first use.
  Future<void> load() => _serial(_loaded);

  /// Whether this device has keys (stored or adopted).
  Future<bool> get hasDeviceKeys =>
      _serial(() async => (await _loaded()).deviceKeys != null);

  /// Creates this device's keys and stores them. Upload the returned bundle
  /// (and one-time keys, via [updateDeviceKeys]) to the key directory.
  Future<CreatedDeviceKeys> createDeviceKeys({
    DeviceKeys deviceKeys = const RustDeviceKeys(),
  }) => _serial(() async {
    final state = await _loaded();
    final created = await deviceKeys.create(
      user: ownUser,
      deviceId: ownDevice,
      now: _clock(),
    );
    state.deviceKeys = created.deviceKeys;
    await _save();
    return created;
  });

  /// Takes over a DeviceKeys blob made elsewhere (for example by the
  /// sign-in flow), replacing any held one.
  Future<void> adoptDeviceKeys(Uint8List deviceKeys) => _serial(() async {
    (await _loaded()).deviceKeys = deviceKeys;
    await _save();
  });

  /// Changes the DeviceKeys blob: [change] gets the current blob and
  /// returns the new one plus a result (for example a one-time key batch
  /// to upload). The new blob is stored before the result is returned, and
  /// the replaced one is wiped: [change] must not keep it.
  Future<T> updateDeviceKeys<T>(
    Future<(Uint8List, T)> Function(Uint8List current) change,
  ) => _serial(() async {
    final current = await _deviceKeys();
    final (next, result) = await change(current);
    _state!.deviceKeys = next;
    await _save();
    if (!identical(next, current)) wipe(current);
    return result;
  });

  /// This device's newest bundle (public), from the held DeviceKeys blob.
  Future<DeviceBundle> deviceBundle({
    DeviceKeys deviceKeys = const RustDeviceKeys(),
  }) => _serial(() async => deviceKeys.bundle(await _deviceKeys()));

  /// Accepts a peer device's new signing key after a "safety number
  /// changed" warning: the next session with it pins the new key.
  Future<void> trustNewIdentity(DeviceAddress device) => _serial(() async {
    final state = await _loaded();
    state.pins.remove(device);
    _stale.add(device);
    await _save();
  });

  /// Starts a new session with [device] on the next message (for example
  /// when it reported that it couldn't decrypt). The old sessions stay, so
  /// messages already on their way still open.
  Future<void> resetSession(DeviceAddress device) =>
      _serial(() async => _stale.add(device));

  /// Forgets the cached device list of [user] (for example when a device
  /// list change is announced), so the next message fetches it again.
  void refreshDevices(String user) => _deviceLists.remove(user);

  /// Stops [oneTimeKeysUsed]. Call when the account signs out, after
  /// [clear].
  void dispose() => unawaited(_oneTimeKeysUsed.close());

  /// Forgets everything (sign-out).
  Future<void> clear() => _serial(() async {
    _state?.wipeSecrets();
    _state = null;
    _deviceLists.clear();
    _stale.clear();
    await _store.clear();
  });

  Future<List<String>> _devicesOf(String user) async {
    final cached = _deviceLists[user];
    if (cached != null && _clock().difference(cached.$1) < deviceListTtl) {
      return cached.$2;
    }
    final devices = await _keys.listDevices(user);
    _deviceLists[user] = (_clock(), devices);
    return devices;
  }

  /// Encrypts [content] for every device of [jid] and every other device of
  /// this account, starting sessions where needed. Send
  /// [EncryptedMessage.xml] to [jid] only after this returns (the sessions
  /// are already stored).
  ///
  /// Throws [E2eeException] with [E2eeFailure.noRecipients] when [jid] has
  /// no device that can receive it.
  Future<EncryptedMessage> encryptForUser(
    String jid,
    E2eeContent content,
  ) async => (await _encrypt(jid, [jid], content, group: false)).single;

  /// Encrypts [content] once for a group chat: for every device of every
  /// account in [members] (the room's members by real bare JID) and this
  /// account's other devices. The envelope's conversation is [room], so it
  /// can't be replayed into another chat. Send [EncryptedMessage.xml] to
  /// [room] as one groupchat message.
  ///
  /// Devices whose key changed or that can't be reached are left out and
  /// reported, as are members whose device list can't be fetched; sending
  /// to the others goes on. Throws [E2eeException] with
  /// [E2eeFailure.noRecipients] when no other member has a device that can
  /// receive it (or, alone in the room, when we have no other device).
  Future<EncryptedMessage> encryptForGroup(
    String room,
    Iterable<String> members,
    E2eeContent content,
  ) async => (await _encrypt(room, members, content, group: true)).single;

  /// Like [encryptForGroup], but splits the recipient devices over several
  /// envelopes when one would be larger than [maxXmlBytes] as XML (each
  /// device is in exactly one; send each as its own groupchat message).
  /// Devices whose session is not confirmed yet cost about 7.8 KB each in
  /// base64, so a group with a handful of silent members already passes
  /// the server's stanza limit. Receivers drop envelopes not addressed to
  /// them silently, and repeats of a content id.
  Future<List<EncryptedMessage>> encryptForGroupSplit(
    String room,
    Iterable<String> members,
    E2eeContent content, {
    required int maxXmlBytes,
  }) => _encrypt(room, members, content, group: true, maxXmlBytes: maxXmlBytes);

  Future<List<EncryptedMessage>> _encrypt(
    String conversation,
    Iterable<String> users,
    E2eeContent content, {
    required bool group,
    int? maxXmlBytes,
  }) => _serial(() async {
    final bytes = content.encode();
    final tooLarge = bytes.length > E2eeContent.maxBytes;
    wipe(bytes);
    if (tooLarge) {
      throw const E2eeException(E2eeFailure.badContent, 'too large');
    }
    final deviceKeys = await _deviceKeys();
    final state = _state!;
    final members = {for (final u in users) u.split('/').first}
      ..remove(ownUser);
    final targets = <DeviceAddress>{};
    for (final user in [...members, ownUser]) {
      try {
        for (final d in await _devicesOf(user)) {
          targets.add(DeviceAddress(user, d));
        }
      } catch (_) {
        // One member's directory entry failing must not stop the
        // group; a direct chat has no one else to send to.
        if (!group || user == ownUser) rethrow;
      }
    }
    targets.remove(self);
    final jid = group ? null : conversation;

    final changed = <DeviceAddress>[];
    final unavailable = <DeviceAddress>[];
    final ready = <DeviceAddress>[];
    for (final device in targets.toList()..sort()) {
      if (state.records.containsKey(device) && !_stale.contains(device)) {
        ready.add(device);
        continue;
      }
      try {
        final peer = await _keys.fetchBundle(
          device.user,
          device.device,
          claim: true,
        );
        if (peer == null) {
          unavailable.add(device);
          continue;
        }
        final started = await rust.startSession(
          deviceKeys: deviceKeys,
          peerUser: device.user,
          peerDevice: device.device,
          bundle: peer.bundle,
          oneTimeX25519: peer.oneTimeX25519,
          oneTimeMlKem: peer.oneTimeMlKem768,
          pinnedSigningKey: state.pins[device],
          sessionRecord: state.records[device],
          now: _now,
        );
        state.records[device] = started.sessionRecord;
        state.pins[device] = started.signingKey;
        _stale.remove(device);
        ready.add(device);
      } on E2eeError catch (e) {
        (e.kind == E2eeErrorKind.safetyNumberChanged ? changed : unavailable)
            .add(device);
      }
    }
    // Started sessions are kept even if nothing else succeeds.
    await _save();

    if (group && members.isNotEmpty && !ready.any((d) => d.user != ownUser)) {
      throw const E2eeException(
        E2eeFailure.noRecipients,
        'no member of the group can receive',
      );
    }
    if (jid != null && !ready.any((d) => d.user == jid) && jid != ownUser) {
      final peerChanged = changed.where((d) => d.user == jid);
      if (peerChanged.isNotEmpty) {
        throw E2eeException(
          E2eeFailure.safetyNumberChanged,
          'the recipient\'s keys changed',
          device: peerChanged.first,
        );
      }
      throw const E2eeException(
        E2eeFailure.noRecipients,
        'no device of the recipient can receive',
      );
    }
    if (ready.isEmpty) {
      throw const E2eeException(E2eeFailure.noRecipients, 'no devices');
    }

    EncryptedMessage message(Uint8List envelope, List<DeviceAddress> to) =>
        EncryptedMessage(
          to: conversation,
          envelope: envelope,
          recipients: to,
          safetyNumberChanged: changed,
          unavailable: unavailable,
        );
    final whole = await _sealFor(conversation, ready, content);
    if (maxXmlBytes == null ||
        ready.length < 2 ||
        message(whole, ready).xml.length <= maxXmlBytes) {
      return [message(whole, ready)];
    }
    // Too large: split the devices into parts that fit. The first try
    // estimates how many parts; a part that still doesn't fit is halved.
    // (The discarded envelopes only skip one message key per device.)
    final parts = <EncryptedMessage>[];
    final size = message(whole, ready).xml.length;
    final count = (size / (maxXmlBytes * 0.9)).ceil().clamp(2, ready.length);
    final pending = <List<DeviceAddress>>[
      for (var i = 0; i < count; i++)
        ready.sublist(
          ready.length * i ~/ count,
          ready.length * (i + 1) ~/ count,
        ),
    ];
    while (pending.isNotEmpty) {
      final devices = pending.removeAt(0);
      if (devices.isEmpty) continue;
      final sealed = message(
        await _sealFor(conversation, devices, content),
        devices,
      );
      if (sealed.xml.length > maxXmlBytes && devices.length > 1) {
        final half = devices.length ~/ 2;
        pending.insertAll(0, [devices.sublist(0, half), devices.sublist(half)]);
        continue;
      }
      // A single device that still doesn't fit goes as it is: sending it
      // fails with the server's reason.
      parts.add(sealed);
    }
    return parts;
  });

  /// Seals [content] for [devices] (sessions ready) and stores the
  /// advanced sessions.
  Future<Uint8List> _sealFor(
    String conversation,
    List<DeviceAddress> devices,
    E2eeContent content,
  ) async {
    final state = _state!;
    final bytes = content.encode();
    final rust.SealedEnvelope sealed;
    try {
      sealed = await rust.encryptEnvelope(
        senderUser: ownUser,
        senderDevice: ownDevice,
        conversation: conversation,
        content: bytes,
        recipients: [
          for (final d in devices)
            rust.RecipientSession(
              user: d.user,
              deviceId: d.device,
              sessionRecord: state.records[d]!,
            ),
        ],
      );
    } on E2eeError catch (e) {
      throw _failure(e);
    } finally {
      wipe(bytes);
    }
    for (final s in sealed.sessions) {
      state.records[DeviceAddress(s.user, s.deviceId)] = s.sessionRecord;
    }
    await _save();
    return sealed.envelope;
  }

  /// Decrypts an envelope addressed to this device. [from] is the stanza's
  /// sender (bare or full JID; for a group message the sender's real JID);
  /// when given it must be the envelope's sender account.
  ///
  /// [room]: the envelope arrived as a message of that group chat, and must
  /// be addressed to it. Without it, an envelope from another account must
  /// be addressed to this one (a direct message can't claim a room or
  /// another chat). Otherwise [E2eeFailure.wrongConversation].
  ///
  /// Throws [E2eeException]: [E2eeFailure.duplicate] means drop silently;
  /// [E2eeFailure.noSession] and [E2eeFailure.undecryptable] mean the
  /// message is lost and the next message to that device starts a new
  /// session.
  Future<DecryptedMessage> decrypt(
    Uint8List envelope, {
    String? from,
    String? room,
  }) => _serial(() async {
    final deviceKeys = await _deviceKeys();
    final state = _state!;
    final rust.EnvelopeInfo info;
    try {
      info = await rust.envelopeInfo(
        envelope: envelope,
        ownUser: ownUser,
        ownDevice: ownDevice,
      );
    } on E2eeError catch (e) {
      throw _failure(e);
    }
    final sender = DeviceAddress(info.senderUser, info.senderDevice);
    if (from != null && from.split('/').first != info.senderUser) {
      throw E2eeException(
        E2eeFailure.wrongSender,
        'stanza sender is not the envelope sender',
        device: sender,
      );
    }
    // Checked before opening (no session state is used up), and again
    // below on the authenticated value.
    void checkConversation(String conversation) {
      final expected = room ?? (info.senderUser == ownUser ? null : ownUser);
      if (expected != null && conversation != expected) {
        throw E2eeException(
          E2eeFailure.wrongConversation,
          'addressed to another conversation',
          device: sender,
        );
      }
    }

    checkConversation(info.conversation);
    if (!info.forThisDevice) {
      throw E2eeException(
        E2eeFailure.notForThisDevice,
        'not addressed to this device',
        device: sender,
      );
    }

    Future<rust.OpenedEnvelope> open(Uint8List? bundle) => rust.decryptEnvelope(
      deviceKeys: deviceKeys,
      envelope: envelope,
      sessionRecord: state.records[sender],
      senderBundle: bundle,
      pinnedSigningKey: state.pins[sender],
      now: _now,
    );

    rust.OpenedEnvelope opened;
    try {
      // A session start with no record: fetch the bundle right away.
      final needsBundle =
          info.startsSession && !state.records.containsKey(sender);
      try {
        opened = await open(needsBundle ? await _senderBundle(sender) : null);
      } on E2eeError catch (e) {
        if (e.kind != E2eeErrorKind.senderBundleNeeded) rethrow;
        opened = await open(await _senderBundle(sender));
      }
    } on E2eeError catch (e) {
      if (e.kind == E2eeErrorKind.noSession ||
          e.kind == E2eeErrorKind.undecryptable) {
        _stale.add(sender);
      }
      throw _failure(e, sender);
    }

    checkConversation(opened.conversation);
    final usedOneTimeKeys = opened.deviceKeys != null;
    if (opened.deviceKeys case final keys?) state.deviceKeys = keys;
    if (opened.senderSigningKey case final key?) state.pins[sender] = key;
    state.records[sender] = opened.sessionRecord;
    if (opened.newSession) {
      _stale.remove(sender);
      // A device we hadn't seen: its account's list is out of date.
      if (!(_deviceLists[sender.user]?.$2.contains(sender.device) ?? true)) {
        _deviceLists.remove(sender.user);
      }
    }
    await _save();
    if (usedOneTimeKeys) {
      wipe(deviceKeys);
      if (!_oneTimeKeysUsed.isClosed) _oneTimeKeysUsed.add(null);
    }

    final E2eeContent content;
    try {
      content = E2eeContent.decode(opened.content);
    } on FormatException catch (e) {
      throw E2eeException(E2eeFailure.badContent, e.message, device: sender);
    } finally {
      wipe(opened.content);
    }
    final outgoing = sender.user == ownUser;
    return DecryptedMessage(
      content: content,
      sender: sender,
      conversation: opened.conversation,
      chatJid:
          room ??
          (outgoing || opened.conversation != ownUser
              ? opened.conversation
              : sender.user),
      group: room != null,
      outgoing: outgoing,
      newSession: opened.newSession,
    );
  });

  Future<Uint8List?> _senderBundle(DeviceAddress sender) async =>
      (await _keys.fetchBundle(
        sender.user,
        sender.device,
        claim: false,
      ))?.bundle;

  static E2eeException _failure(E2eeError e, [DeviceAddress? device]) {
    final failure = switch (e.kind) {
      E2eeErrorKind.notForThisDevice => E2eeFailure.notForThisDevice,
      E2eeErrorKind.duplicate => E2eeFailure.duplicate,
      E2eeErrorKind.undecryptable => E2eeFailure.undecryptable,
      E2eeErrorKind.noSession ||
      E2eeErrorKind.senderBundleNeeded => E2eeFailure.noSession,
      E2eeErrorKind.safetyNumberChanged => E2eeFailure.safetyNumberChanged,
      E2eeErrorKind.invalidInput => E2eeFailure.badContent,
      _ => E2eeFailure.failed,
    };
    return E2eeException(failure, e.reason, device: device);
  }
}
