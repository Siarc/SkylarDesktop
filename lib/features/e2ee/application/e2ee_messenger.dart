import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../account/application/account_controller.dart';
import '../../xmpp/xmpp_client.dart';
import '../../xmpp/xmpp_controller.dart';
import '../data/envelope_xml.dart';
import '../domain/e2ee_content.dart';
import 'e2ee_service.dart';

/// How an envelope is handed to the server (docs/E2EE_ENVELOPE.md,
/// section 2).
enum E2eeDelivery {
  /// A chat message (text, correction, reaction): `<store/>`, the fixed
  /// fallback body and kept in the outbox until the server acks it.
  message(StoreHint.store, outbox: true, fallbackBody: true),

  /// A receipt or read marker: delivered offline but kept out of the
  /// archive (`<no-permanent-store/>`), no body, kept in the outbox.
  control(StoreHint.noPermanentStore, outbox: true, fallbackBody: false),

  /// Typing: only to online devices (`<no-store/>`), never re-sent.
  ephemeral(StoreHint.noStore, outbox: false, fallbackBody: false),

  /// A call signal: the server's own rules (offline copies are recorded as
  /// missed calls), never re-sent (a late ring is useless).
  call(StoreHint.none, outbox: false, fallbackBody: false);

  const E2eeDelivery(
    this.storeHint, {
    required this.outbox,
    required this.fallbackBody,
  });

  final StoreHint storeHint;
  final bool outbox;
  final bool fallbackBody;
}

/// An envelope sent: the stanza id (for server acks and failures) and what
/// the encryption reported.
class E2eeSent {
  const E2eeSent({required this.stanzaId, required this.message});

  final String stanzaId;
  final EncryptedMessage message;
}

/// One incoming envelope, after decrypting it (or failing to).
sealed class E2eeIncoming {
  const E2eeIncoming({required this.from, required this.stanzaId, this.room});

  /// The sender (full JID as received; in a group chat, the sender's real
  /// JID as the room reported it).
  final String from;

  /// The stanza id, when it had one.
  final String? stanzaId;

  /// The group chat it arrived in, or null for a direct message.
  final String? room;

  /// [from] without the resource.
  String get fromUser => from.split('/').first;
}

/// Decrypted and authenticated.
class E2eeReceived extends E2eeIncoming {
  const E2eeReceived({
    required super.from,
    required super.stanzaId,
    required this.message,
    super.room,
  });

  final DecryptedMessage message;
}

/// An envelope addressed to this device that could not be opened: show a
/// placeholder ("Couldn't decrypt this message"). Duplicates, envelopes for
/// other devices and forged senders never get here; they are only logged.
class E2eeUndecryptable extends E2eeIncoming {
  const E2eeUndecryptable({
    required super.from,
    required super.stanzaId,
    required this.failure,
    this.device,
    super.room,
  });

  final E2eeFailure failure;

  /// The sending device, when known (for [E2eeFailure.safetyNumberChanged]:
  /// the device whose key changed).
  final DeviceAddress? device;
}

/// The Skylar encrypted envelope on XMPP: sends contents as
/// `<skylar-enc xmlns="urn:skylar:e2ee:0">` payloads and decrypts the ones
/// that arrive, each exactly once.
///
/// There is one per signed-in account (see [e2eeMessengerProvider]); the
/// chat repository and the call layer both read [incoming]. Decrypting
/// changes the session state, so it must never happen twice for the same
/// stanza: late listeners get the results so far replayed instead.
class E2eeMessenger {
  E2eeMessenger({
    required this.transport,
    required this.service,
    void Function(String line)? log,
    this.maxReplay = 2000,
  }) : _log = log ?? ((_) {}) {
    transport.registerPayloadNamespace(EnvelopeXml.namespace);
    _sub = transport.events
        .where(
          (e) =>
              e.kind == XmppEventKind.payload &&
              e.namespace == EnvelopeXml.namespace,
        )
        .listen(_onPayload);
  }

  /// XEP-0380 name of the encryption.
  static const encryptionName = 'Skylar';

  /// Largest payload the XMPP core sends (`MAX_PAYLOAD_BYTES` in
  /// skylar-xmpp-core's payload.rs); larger group envelopes are split.
  static const maxPayloadBytes = 60000;

  final XmppPayloadTransport transport;
  final E2eeService service;
  final int maxReplay;
  final void Function(String line) _log;

  late final StreamSubscription<XmppEvent> _sub;
  final _live = StreamController<E2eeIncoming>.broadcast();
  final List<E2eeIncoming> _history = [];

  /// (sender account, stanza id) already handled.
  final Set<String> _seen = {};
  final List<String> _seenOrder = [];
  Future<void> _chain = Future.value();
  bool _disposed = false;

  /// This account's bare JID.
  String get ownUser => service.ownUser;

  /// Every incoming envelope of this account so far, then live ones, in
  /// arrival order.
  Stream<E2eeIncoming> get incoming {
    late final StreamController<E2eeIncoming> controller;
    StreamSubscription<E2eeIncoming>? live;
    controller = StreamController<E2eeIncoming>(
      onListen: () {
        for (final e in List.of(_history)) {
          controller.add(e);
        }
        live = _live.stream.listen(controller.add, onDone: controller.close);
      },
      onCancel: () => live?.cancel(),
    );
    return controller.stream;
  }

  /// Encrypts [content] for every device of [to] (a bare JID) and this
  /// account's other devices, then sends it. Throws [E2eeException] when it
  /// can't be encrypted, or the transport's error (not connected, too
  /// large) when it can't be sent.
  Future<E2eeSent> send(
    String to,
    E2eeContent content, {
    E2eeDelivery delivery = E2eeDelivery.message,
  }) async {
    final peer = to.split('/').first;
    final encrypted = await service.encryptForUser(peer, content);
    final stanzaId = transport.sendPayload(
      to: peer,
      xml: encrypted.xml,
      storeHint: delivery.storeHint,
      outbox: delivery.outbox,
      fallbackBody: delivery.fallbackBody ? EnvelopeXml.fallbackBody : null,
      encryptionName: encryptionName,
    );
    if (encrypted.safetyNumberChanged.isNotEmpty) {
      _log(
        'E2EE: left out ${encrypted.safetyNumberChanged.length} device(s) '
        'of $peer whose safety number changed',
      );
    }
    return E2eeSent(stanzaId: stanzaId, message: encrypted);
  }

  /// Encrypts [content] once for every device of [members] (the room's
  /// members by real bare JID) and this account's other devices, and sends
  /// it to [room] as one group chat message (docs/E2EE_ENVELOPE.md,
  /// section 8). Throws like [send].
  Future<E2eeSent> sendToRoom(
    String room,
    Iterable<String> members,
    E2eeContent content, {
    E2eeDelivery delivery = E2eeDelivery.message,
  }) async {
    // Split over several stanzas when one envelope would pass the stanza
    // limit (many devices whose sessions are not confirmed yet).
    final parts = await service.encryptForGroupSplit(
      room,
      members,
      content,
      maxXmlBytes: maxPayloadBytes,
    );
    late String stanzaId;
    for (final part in parts) {
      stanzaId = transport.sendPayload(
        to: room,
        xml: part.xml,
        storeHint: delivery.storeHint,
        outbox: delivery.outbox,
        fallbackBody: delivery.fallbackBody ? EnvelopeXml.fallbackBody : null,
        encryptionName: encryptionName,
      );
      // The room reflects it back to us: nothing in it for this device.
      _remember('$room\u0002$ownUser\u0000$stanzaId');
    }
    final first = parts.first;
    final left = first.safetyNumberChanged.length + first.unavailable.length;
    if (left > 0) {
      _log('E2EE: left out $left device(s) of $room\'s members');
    }
    if (parts.length > 1) {
      _log('E2EE: message to $room split into ${parts.length} stanzas');
    }
    // The last stanza stands for the message (acks come in order).
    return E2eeSent(
      stanzaId: stanzaId,
      message: EncryptedMessage(
        to: room,
        envelope: parts.last.envelope,
        recipients: [for (final p in parts) ...p.recipients],
        safetyNumberChanged: first.safetyNumberChanged,
        unavailable: first.unavailable,
      ),
    );
  }

  void dispose() {
    _disposed = true;
    _sub.cancel();
    _live.close();
  }

  // --- incoming -------------------------------------------------------------

  void _onPayload(XmppEvent e) {
    // A group message: the sender is who the room says sent it (real JID;
    // Skylar rooms are non-anonymous). Without it the envelope can't be
    // checked against its sender, so it is dropped.
    final room = e.groupchat ? e.room : null;
    if (e.groupchat && room == null) return;
    final from = room == null ? e.jid : e.realJid;
    if (from == null) {
      if (room != null) _log('E2EE: dropped a message in $room with no sender');
      return;
    }
    // Our own envelope coming back (this device's message in the archive,
    // or a copy reflected to us): it holds nothing for this device.
    if (e.outgoing && from == '$ownUser/${service.ownDevice}') return;
    final id = e.id;
    // The same stanza can arrive more than once: live and again from the
    // archive after a fresh session (catch-up), or re-sent from the
    // sender's outbox. Drop repeats here, before decrypting: an envelope
    // already opened can't be opened again (its one-time keys are gone),
    // and must not turn into a "couldn't decrypt" placeholder. Keys: the
    // sender's own id (origin id, else the stanza's id) per sender
    // account, and our server's archive id.
    final senderId = e.originId ?? id;
    // A room's archive ids are its own, not our account's.
    final scope = room == null ? '' : '$room\u0002';
    final keys = [
      if (senderId != null) '$scope${from.split('/').first}\u0000$senderId',
      if (e.stanzaId case final archiveId?) '\u0001$scope$archiveId',
    ];
    if (keys.any(_seen.contains)) {
      // Remember the other key too, for a later copy that only has it.
      keys.forEach(_remember);
      return;
    }
    keys.forEach(_remember);
    // One at a time, in arrival order.
    _chain = _chain.then((_) => _open(from, id, e.text ?? '', room));
  }

  void _remember(String key) {
    if (!_seen.add(key)) return;
    _seenOrder.add(key);
    if (_seenOrder.length > maxReplay * 2) {
      _seen.remove(_seenOrder.removeAt(0));
    }
  }

  Future<void> _open(String from, String? id, String xml, String? room) async {
    if (_disposed) return;
    final bytes = _envelopeOf(xml);
    if (bytes == null) {
      _log('E2EE: malformed envelope from $from');
      return _emit(
        E2eeUndecryptable(
          from: from,
          stanzaId: id,
          failure: E2eeFailure.failed,
          room: room,
        ),
      );
    }
    try {
      final message = await service.decrypt(bytes, from: from, room: room);
      if (_disposed) return;
      _emit(
        E2eeReceived(from: from, stanzaId: id, message: message, room: room),
      );
    } on E2eeException catch (e) {
      if (_disposed) return;
      // Only the kind and the device: never content or keys.
      _log(
        'E2EE: envelope ${id ?? '?'} from $from not opened: '
        '${e.failure.name}${e.device == null ? '' : ' (${e.device})'}',
      );
      switch (e.failure) {
        // An envelope not addressed to this device is dropped silently, in
        // groups too: the sender didn't know this device yet (it joined or
        // was added after they last fetched our device list), and a note
        // in every group for every such message would be noise. The
        // sender's next message, after its device list cache expires,
        // includes us (docs/E2EE_ENVELOPE.md, section 8).
        case E2eeFailure.duplicate ||
            E2eeFailure.notForThisDevice ||
            E2eeFailure.wrongSender ||
            E2eeFailure.wrongConversation ||
            E2eeFailure.notReady:
          return;
        case E2eeFailure.undecryptable ||
            E2eeFailure.noSession ||
            E2eeFailure.safetyNumberChanged ||
            E2eeFailure.noRecipients ||
            E2eeFailure.badContent ||
            E2eeFailure.failed:
          _emit(
            E2eeUndecryptable(
              from: from,
              stanzaId: id,
              failure: e.failure,
              device: e.device,
              room: room,
            ),
          );
      }
    } catch (e) {
      if (_disposed) return;
      _log('E2EE: envelope ${id ?? '?'} from $from not opened: $e');
      _emit(
        E2eeUndecryptable(
          from: from,
          stanzaId: id,
          failure: E2eeFailure.failed,
          room: room,
        ),
      );
    }
  }

  void _emit(E2eeIncoming item) {
    _history.add(item);
    if (_history.length > maxReplay) {
      _history.removeRange(0, _history.length - maxReplay);
    }
    if (!_live.isClosed) _live.add(item);
  }

  /// The envelope bytes inside `<skylar-enc …>BASE64</skylar-enc>`.
  static Uint8List? _envelopeOf(String xml) {
    final open = xml.indexOf('>');
    final close = xml.lastIndexOf('</');
    if (open < 0 || close <= open || xml[open - 1] == '/') return null;
    final text = xml.substring(open + 1, close);
    if (text.contains('<')) return null;
    final bytes = EnvelopeXml.fromText(text);
    return bytes == null || bytes.isEmpty ? null : bytes;
  }
}

/// The signed-in phone account's [E2eeMessenger] over the XMPP connection,
/// or null (signed out, or the developer password sign-in, which stays in
/// plain text).
final e2eeMessengerProvider = Provider<E2eeMessenger?>((ref) {
  final service = ref.watch(e2eeServiceProvider);
  if (service == null) return null;
  final messenger = E2eeMessenger(
    transport: ref.read(xmppControllerProvider.notifier),
    service: service,
    log: (line) {
      if (ref.mounted) ref.read(xmppLogProvider.notifier).add(line);
    },
  );
  ref.onDispose(messenger.dispose);
  return messenger;
});
