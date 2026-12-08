import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:livekit_client/livekit_client.dart';

import '../../../core/config/dev_config.dart';
import '../../account/application/account_controller.dart';
import '../../xmpp/xmpp_controller.dart';
import '../../e2ee/application/e2ee_messenger.dart';
import '../data/call_signal_channel.dart';
import '../data/dev_call_seeds.dart';
import '../data/dev_livekit_token.dart';
import '../data/skylar_e2ee.dart';
import '../domain/call_record.dart';
import '../domain/call_signal.dart';

export '../domain/call_record.dart' show CallDirection;

sealed class CallState {
  const CallState();
}

class CallIdle extends CallState {
  const CallIdle();
}

/// Someone is calling us; we ring until [CallController.accept],
/// [CallController.decline], the caller cancels, or the ring times out.
class CallIncoming extends CallState {
  const CallIncoming({
    required this.peerJid,
    required this.callId,
    required this.video,
  });

  final String peerJid;
  final String callId;

  /// The caller asked for video.
  final bool video;
}

enum CallPhase {
  /// Outgoing: ringing the other side.
  calling,

  /// Answered; waiting for the other side's media to arrive.
  connecting,

  /// Both are in the room.
  connected,
}

/// A call we placed or answered, from "Calling…" to hang-up.
class CallActive extends CallState {
  const CallActive({
    required this.peerJid,
    required this.callId,
    required this.direction,
    required this.video,
    required this.phase,
    required this.startedAt,
    this.room,
    this.connectedAt,
    this.encrypted = false,
    this.warning,
  });

  final String peerJid;

  /// Also the LiveKit room name.
  final String callId;
  final CallDirection direction;

  /// Started as a video call. The camera can be switched on or off later.
  final bool video;
  final CallPhase phase;
  final DateTime startedAt;

  /// Set once we are in the LiveKit room. A ChangeNotifier: listen to it for
  /// participant and track changes.
  final Room? room;

  /// When the other side joined; the call timer runs from here.
  final DateTime? connectedAt;

  /// End-to-end encrypted with 256-bit keys.
  final bool encrypted;

  /// A problem during the call, e.g. no camera, or a peer whose media was
  /// refused.
  final String? warning;

  CallActive copyWith({
    CallPhase? phase,
    Room? room,
    DateTime? connectedAt,
    bool? encrypted,
    String? warning,
  }) => CallActive(
    peerJid: peerJid,
    callId: callId,
    direction: direction,
    video: video,
    phase: phase ?? this.phase,
    startedAt: startedAt,
    room: room ?? this.room,
    connectedAt: connectedAt ?? this.connectedAt,
    encrypted: encrypted ?? this.encrypted,
    warning: warning ?? this.warning,
  );
}

/// Shown briefly after a call ends for a reason the user did not cause
/// (declined, no answer, the other side hung up, an error).
class CallEnded extends CallState {
  const CallEnded({this.peerJid, required this.message, this.failed = false});

  final String? peerJid;
  final String message;
  final bool failed;
}

final callControllerProvider = NotifierProvider<CallController, CallState>(
  CallController.new,
);

/// Whether calls use LiveKit end-to-end encryption (256-bit, HKDF, keys from
/// the Rust core). On by default; `SKYLAR_CALL_E2EE=false` turns it off for
/// debugging on platforms that cannot do 256-bit yet (Windows, Linux).
final callEncryptionProvider = Provider<bool>(
  (ref) => DevConfig.callEncryption,
);

/// Source of the call seeds; see [CallSeedSource].
final callSeedSourceProvider = Provider<CallSeedSource>(
  (ref) => const DevCallSeeds(),
);

/// Whether joining a call turns on microphone (and camera for video).
/// Integration tests set it to false to avoid the OS permission prompts.
final callPublishMediaProvider = Provider<bool>((ref) => true);

/// Where call signals go and come from: the XMPP connection.
final callTransportProvider = Provider<XmppCallTransport>(
  (ref) => ref.read(xmppControllerProvider.notifier),
);

/// How call signals travel: inside the encrypted envelope for the
/// phone-signed-in account, in plain text only for the developer password
/// sign-in (debug builds).
final callSignalChannelProvider = Provider<CallSignalChannel>((ref) {
  final account = ref.watch(callAccountProvider);
  final messenger = ref.watch(e2eeMessengerProvider);
  if (messenger != null && messenger.ownUser == account) {
    return EncryptedCallSignalChannel(messenger);
  }
  return PlainCallSignalChannel(ref.watch(callTransportProvider));
});

/// The signed-in account (bare JID), or null. Stays set while reconnecting.
final callAccountProvider = Provider<String?>(
  (ref) => ref.watch(
    xmppControllerProvider.select(
      (s) => switch (s) {
        XmppOnline(:final account) => account,
        XmppConnecting(:final account, reconnecting: true) => account,
        _ => null,
      },
    ),
  ),
);

/// What joining a LiveKit room needs: server, token and our identity.
typedef CallJoinPass = ({String url, String token, String identity});

/// Gets a [CallJoinPass] for a room as an account (bare JID).
typedef CallJoinPassSource = Future<CallJoinPass> Function({
  required String room,
  required String account,
});

/// Where LiveKit tokens come from, or null when calls are not available.
///
/// Signed in by phone: the Skylar server issues them (`POST
/// /v2/calls/token`), so no LiveKit secret is in the app. Otherwise, only
/// for the old dev password sign-in, the app mints its own from
/// [DevConfig] (debug builds only, see [mintDevLivekitToken]).
final callJoinPassProvider = Provider<CallJoinPassSource?>((ref) {
  final signedIn = ref.watch(
    accountControllerProvider.select((s) => s is AccountSignedIn),
  );
  if (signedIn) {
    final controller = ref.read(accountControllerProvider.notifier);
    return ({required room, required account}) async {
      final pass = await controller.callToken(room);
      return (url: pass.url, token: pass.token, identity: pass.identity);
    };
  }
  final url = DevConfig.livekitUrl;
  final key = DevConfig.livekitApiKey;
  final secret = DevConfig.livekitApiSecret;
  if (url == null || key == null || secret == null) return null;
  return ({required room, required account}) async {
    final identity = livekitIdentity(account);
    return (
      url: url,
      identity: identity,
      token: mintDevLivekitToken(
        apiKey: key,
        apiSecret: secret,
        room: room,
        identity: identity,
        name: account.split('@').first,
      ),
    );
  };
});

/// How long a call rings before it counts as unanswered.
final callRingTimeoutProvider = Provider<Duration>(
  (ref) => const Duration(seconds: 45),
);

/// How long an answered call may take for both sides to be in the room.
final callConnectTimeoutProvider = Provider<Duration>(
  (ref) => const Duration(seconds: 30),
);

/// LiveKit identity for an account: `"<bare JID>#<random hex>"`, as Android
/// uses. The suffix keeps two devices of one account apart.
String livekitIdentity(String bareJid) {
  final r = Random.secure();
  final hex = List.generate(
    4,
    (_) => r.nextInt(256),
  ).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  return '$bareJid#$hex';
}

/// The account part of a LiveKit identity.
String bareJidOfIdentity(String identity) => identity.split('#').first;

String _bare(String jid) => jid.split('/').first;

/// 1:1 calls like a phone: ring, answer or decline, hang up.
///
/// Signalling goes over XMPP ([CallSignal], modelled on Android's `call_inv`
/// / `call_acc`); media over LiveKit with end-to-end encryption configured
/// like Android (see [SkylarE2ee]). The caller joins a fresh random room,
/// then rings; the callee joins it on answering.
///
/// LiveKit tokens come from [callJoinPassProvider] (the Skylar server, or
/// dev-minted for the old password sign-in); seeds from
/// [callSeedSourceProvider]; signals travel through
/// [callSignalChannelProvider] (encrypted for phone sign-in).
class CallController extends Notifier<CallState> {
  /// An invite older than this is not rung: it was stored while we were
  /// offline. It still shows as a missed call.
  static const inviteMaxAge = Duration(seconds: 60);

  /// How long the "call ended" notice stays.
  static const endedNoticeDuration = Duration(seconds: 2);

  Room? _room;
  EventsListener<RoomEvent>? _listener;

  /// Native key provider of the current call. LiveKit does not dispose it,
  /// so we do, to drop the keys it holds when the call ends.
  BaseKeyProvider? _keyProvider;

  /// Bumped whenever a call ends or another starts. Work that finds it
  /// changed after an await belongs to an old call and must not touch state.
  int _generation = 0;

  StreamSubscription<IncomingCallSignal>? _signals;
  CallSignalChannel? _channel;
  String? _account;
  Timer? _ringTimer;
  Timer? _endedTimer;

  /// Invites already handled. The XMPP layer replays a session's events to
  /// new listeners, and the server may redeliver; ring only once.
  final Set<String> _seenInvites = {};

  @override
  CallState build() {
    ref.onDispose(() {
      _generation++;
      _signals?.cancel();
      _ringTimer?.cancel();
      _endedTimer?.cancel();
      unawaited(_teardownRoom());
    });
    ref.listen<String?>(
      callAccountProvider,
      (_, _) => _listenForSignals(),
      fireImmediately: true,
    );
    ref.listen<CallSignalChannel>(
      callSignalChannelProvider,
      (_, _) => _listenForSignals(),
    );
    return const CallIdle();
  }

  // --- public API -----------------------------------------------------------

  /// Calls [peerJid]. With [video] false it is a voice call; the camera can
  /// still be turned on during the call.
  Future<void> startCall(String peerJid, {required bool video}) async {
    if (state is CallActive || state is CallIncoming) return;
    final peer = _bare(peerJid);
    final account = _account;
    if (account == null) {
      return _showEnded(peer, 'Sign in to make calls', failed: true);
    }
    if (ref.read(callJoinPassProvider) == null) {
      return _showEnded(
        peer,
        'Calls are not configured (config/dev.json)',
        failed: true,
      );
    }
    final generation = _begin();
    final callId = CallSignal.newCallId();
    final call = CallActive(
      peerJid: peer,
      callId: callId,
      direction: CallDirection.outgoing,
      video: video,
      phase: CallPhase.calling,
      startedAt: DateTime.now(),
    );
    state = call;

    // Join first, then ring (as Android does), so the room is ready when
    // the other side answers.
    final joined = await _joinRoom(call, generation);
    if (!joined || generation != _generation) return;
    final rang = await _send(peer, CallSignalType.invite, callId, video: video);
    if (generation != _generation) return;
    if (!rang) {
      return _finish(
        CallOutcome.failed,
        notice: 'Could not reach ${_name(peer)}',
        failed: true,
      );
    }
    _ringTimer = Timer(ref.read(callRingTimeoutProvider), () {
      if (_isCurrent(callId) && _active?.phase == CallPhase.calling) {
        unawaited(_send(peer, CallSignalType.cancel, callId));
        _finish(CallOutcome.noAnswer, notice: 'No answer');
      }
    });
  }

  /// Answers the ringing call. [video] defaults to what the caller asked
  /// for; false answers with voice only.
  Future<void> accept({bool? video}) async {
    final incoming = state;
    if (incoming is! CallIncoming) return;
    _ringTimer?.cancel();
    final generation = _begin();
    final call = CallActive(
      peerJid: incoming.peerJid,
      callId: incoming.callId,
      direction: CallDirection.incoming,
      video: video ?? incoming.video,
      phase: CallPhase.connecting,
      startedAt: DateTime.now(),
    );
    state = call;
    unawaited(_send(incoming.peerJid, CallSignalType.accept, incoming.callId));
    _startConnectTimer(call.callId);
    await _joinRoom(call, generation);
  }

  void decline() {
    final incoming = state;
    if (incoming is! CallIncoming) return;
    unawaited(_send(incoming.peerJid, CallSignalType.reject, incoming.callId));
    _record(
      callId: incoming.callId,
      peerJid: incoming.peerJid,
      direction: CallDirection.incoming,
      video: incoming.video,
      startedAt: DateTime.now(),
      outcome: CallOutcome.declined,
    );
    _ringTimer?.cancel();
    _generation++;
    state = const CallIdle();
  }

  /// Hangs up, or stops ringing the other side if they have not answered.
  Future<void> hangUp() async {
    final call = _active;
    if (call == null) {
      if (state is CallEnded) _clearEnded();
      return;
    }
    final unanswered =
        call.direction == CallDirection.outgoing &&
        call.phase == CallPhase.calling;
    unawaited(
      _send(
        call.peerJid,
        unanswered ? CallSignalType.cancel : CallSignalType.end,
        call.callId,
      ),
    );
    await _finish(unanswered ? CallOutcome.cancelled : CallOutcome.answered);
  }

  Future<void> setMicrophone(bool on) =>
      _toggleDevice('microphone', (p) => p.setMicrophoneEnabled(on));

  Future<void> setCamera(bool on) =>
      _toggleDevice('camera', (p) => p.setCameraEnabled(on));

  /// Joins [room] directly, without ringing anyone. For the dev-server
  /// integration test only.
  @visibleForTesting
  Future<void> joinTestRoom(String room, {bool? publish}) async {
    final generation = _begin();
    final call = CallActive(
      peerJid: '',
      callId: room,
      direction: CallDirection.outgoing,
      video: false,
      phase: CallPhase.connecting,
      startedAt: DateTime.now(),
    );
    state = call;
    await _joinRoom(call, generation, publish: publish);
  }

  // --- signalling -----------------------------------------------------------

  void _listenForSignals() {
    final account = ref.read(callAccountProvider);
    final channel = account == null
        ? null
        : ref.read(callSignalChannelProvider);
    if (account == _account && identical(channel, _channel)) return;
    _signals?.cancel();
    _signals = null;
    _account = account;
    _channel = channel;
    if (channel == null) return;
    _signals = channel.signals.listen((s) => _onSignal(s.from, s.payload));
  }

  /// Sends a signal; false when it could not be sent (not connected, or it
  /// could not be encrypted).
  Future<bool> _send(
    String to,
    CallSignalType type,
    String callId, {
    bool video = false,
  }) async {
    final channel = _channel;
    if (channel == null) return false;
    try {
      await channel.send(
        to: to,
        payload: CallSignal(
          type: type,
          callId: callId,
          video: video,
          at: DateTime.now(),
        ).encode(),
      );
      return true;
    } catch (e) {
      debugPrint('Call signal ${type.wire} to $to not sent: $e');
      return false;
    }
  }

  void _onSignal(String fromJid, String payload) {
    final from = _bare(fromJid);
    final signal = CallSignal.tryParse(payload);
    if (signal == null || from == _account) return;
    final callId = signal.callId;

    switch (signal.type) {
      case CallSignalType.invite:
        if (!_seenInvites.add(callId)) return;
        void missed() => _record(
          callId: callId,
          peerJid: from,
          direction: CallDirection.incoming,
          video: signal.video,
          startedAt: signal.at,
          outcome: CallOutcome.missed,
        );
        if (DateTime.now().difference(signal.at) > inviteMaxAge) {
          return missed();
        }
        if (state is CallActive || state is CallIncoming) {
          unawaited(_send(from, CallSignalType.busy, callId));
          return missed();
        }
        _clearEnded();
        _ringTimer?.cancel();
        state = CallIncoming(
          peerJid: from,
          callId: callId,
          video: signal.video,
        );
        _ringTimer = Timer(ref.read(callRingTimeoutProvider), () {
          final s = state;
          if (s is CallIncoming && s.callId == callId) {
            missed();
            state = const CallIdle();
          }
        });

      case CallSignalType.cancel || CallSignalType.end:
        final s = state;
        if (s is CallIncoming && s.callId == callId && s.peerJid == from) {
          _ringTimer?.cancel();
          _record(
            callId: callId,
            peerJid: from,
            direction: CallDirection.incoming,
            video: s.video,
            startedAt: DateTime.now(),
            outcome: CallOutcome.missed,
          );
          state = const CallIdle();
        } else if (_isCurrent(callId) && _active!.peerJid == from) {
          unawaited(_finish(CallOutcome.answered, notice: 'Call ended'));
        }

      case CallSignalType.accept:
        final call = _active;
        if (call == null ||
            call.callId != callId ||
            call.peerJid != from ||
            call.direction != CallDirection.outgoing) {
          return;
        }
        _ringTimer?.cancel();
        if (call.phase == CallPhase.calling) {
          state = call.copyWith(phase: CallPhase.connecting);
          _startConnectTimer(callId);
          _checkConnected();
        }

      case CallSignalType.reject || CallSignalType.busy:
        final call = _active;
        if (call == null ||
            call.callId != callId ||
            call.peerJid != from ||
            call.phase != CallPhase.calling) {
          return;
        }
        final busy = signal.type == CallSignalType.busy;
        unawaited(
          _finish(
            busy ? CallOutcome.busy : CallOutcome.declined,
            notice: busy
                ? '${_name(from)} is on another call'
                : '${_name(from)} declined',
          ),
        );
    }
  }

  // --- state helpers --------------------------------------------------------

  CallActive? get _active => switch (state) {
    final CallActive a => a,
    _ => null,
  };

  bool _isCurrent(String callId) => _active?.callId == callId;

  static String _name(String jid) {
    final local = jid.split('@').first;
    return local.isEmpty ? jid : local[0].toUpperCase() + local.substring(1);
  }

  /// Starts a new call: drops any notice and supersedes older work.
  int _begin() {
    _clearEnded();
    _ringTimer?.cancel();
    return ++_generation;
  }

  void _clearEnded() {
    _endedTimer?.cancel();
    _endedTimer = null;
    if (state is CallEnded) state = const CallIdle();
  }

  void _showEnded(String? peer, String message, {bool failed = false}) {
    _endedTimer?.cancel();
    state = CallEnded(peerJid: peer, message: message, failed: failed);
    _endedTimer = Timer(endedNoticeDuration, () {
      if (state is CallEnded) state = const CallIdle();
    });
  }

  void _record({
    required String callId,
    required String peerJid,
    required CallDirection direction,
    required bool video,
    required DateTime startedAt,
    required CallOutcome outcome,
    Duration? duration,
  }) {
    if (peerJid.isEmpty) return;
    ref
        .read(callHistoryProvider.notifier)
        .add(
          CallRecord(
            callId: callId,
            peerJid: peerJid,
            direction: direction,
            video: video,
            startedAt: startedAt,
            outcome: outcome,
            duration: duration,
          ),
        );
  }

  /// Ends the current call: records it, leaves the room, and shows [notice]
  /// if given.
  Future<void> _finish(
    CallOutcome outcome, {
    String? notice,
    bool failed = false,
  }) async {
    final call = _active;
    if (call == null) return;
    _generation++;
    _ringTimer?.cancel();
    final connectedAt = call.connectedAt;
    _record(
      callId: call.callId,
      peerJid: call.peerJid,
      direction: call.direction,
      video: call.video,
      startedAt: call.startedAt,
      outcome: outcome,
      duration: connectedAt == null
          ? null
          : DateTime.now().difference(connectedAt),
    );
    if (notice != null) {
      _showEnded(call.peerJid, notice, failed: failed);
    } else {
      state = const CallIdle();
    }
    await _teardownRoom();
  }

  /// Moves to [CallPhase.connected] once the other side is in the room.
  void _checkConnected() {
    final call = _active;
    final room = _room;
    if (call == null || room == null || call.phase == CallPhase.connected) {
      return;
    }
    final peerIn = room.remoteParticipants.values.any(
      (p) => bareJidOfIdentity(p.identity) == call.peerJid,
    );
    // The peer joins only after answering, so their arrival also counts as
    // an answer if their accept signal is slower than LiveKit.
    if (peerIn) {
      _ringTimer?.cancel();
      state = call.copyWith(
        phase: CallPhase.connected,
        connectedAt: DateTime.now(),
      );
    }
  }

  /// Gives up if the other side answered but never arrives in the room
  /// (crash, network). [_checkConnected] cancels it.
  void _startConnectTimer(String callId) {
    _ringTimer?.cancel();
    _ringTimer = Timer(ref.read(callConnectTimeoutProvider), () {
      final call = _active;
      if (call?.callId == callId && call?.phase == CallPhase.connecting) {
        unawaited(_send(call!.peerJid, CallSignalType.end, callId));
        unawaited(
          _finish(
            CallOutcome.failed,
            notice: 'Could not connect to ${_name(call.peerJid)}',
            failed: true,
          ),
        );
      }
    });
  }

  void _warn(String message) {
    final call = _active;
    if (call != null) state = call.copyWith(warning: message);
  }

  // --- media ----------------------------------------------------------------

  /// Joins the LiveKit room of [call]. Returns false if the join failed (the
  /// call is then finished) or was superseded.
  Future<bool> _joinRoom(
    CallActive call,
    int generation, {
    bool? publish,
  }) async {
    bool current() => generation == _generation;

    final bool publishMedia = publish ?? ref.read(callPublishMediaProvider);
    final passSource = ref.read(callJoinPassProvider);
    final roomName = call.callId;

    Future<bool> fail(String message) async {
      if (current()) {
        if (call.direction == CallDirection.incoming) {
          unawaited(_send(call.peerJid, CallSignalType.end, roomName));
        }
        await _finish(CallOutcome.failed, notice: message, failed: true);
      }
      return false;
    }

    if (passSource == null) {
      return fail('Calls are not configured (config/dev.json)');
    }
    await _teardownRoom();
    if (!current()) return false;

    final account = _account ?? 'desktop-${Random().nextInt(1 << 32)}@local';
    final CallJoinPass pass;
    try {
      pass = await passSource(room: roomName, account: account);
    } catch (e) {
      return fail('Could not start the call: $e');
    }
    if (!current()) return false;
    final identity = pass.identity;

    BaseKeyProvider? keyProvider;
    if (ref.read(callEncryptionProvider)) {
      try {
        keyProvider = await SkylarE2ee.createKeyProvider();
      } catch (e) {
        // Fail closed: never fall back to an unencrypted or 128-bit call.
        return fail(
          'Encrypted calls (256-bit) are not supported on this platform '
          'yet: $e',
        );
      }
      if (!current()) {
        await keyProvider.keyProvider.dispose();
        return false;
      }
    }

    final room = Room(
      roomOptions: keyProvider != null
          ? SkylarE2ee.roomOptions(keyProvider)
          : const RoomOptions(adaptiveStream: true, dynacast: true),
    );
    _room = room;
    _keyProvider = keyProvider;
    final seeds = ref.read(callSeedSourceProvider);

    Future<void> installPeerKey(Participant p) async {
      final provider = keyProvider;
      if (provider == null) return;
      try {
        await SkylarE2ee.installKey(
          provider,
          identity: p.identity,
          seed: seeds.seedFor(
            callId: roomName,
            bareJid: bareJidOfIdentity(p.identity),
          ),
          callId: roomName,
        );
      } catch (e) {
        // Without the key the peer's media is dropped, never played clear.
        if (identical(_room, room)) {
          _warn('Could not set up encryption for ${p.identity}: $e');
        }
      }
    }

    _listener = room.createListener()
      ..on<RoomDisconnectedEvent>((e) {
        if (identical(_room, room)) {
          final unanswered = _active?.phase == CallPhase.calling;
          if (unanswered) {
            unawaited(_send(call.peerJid, CallSignalType.cancel, roomName));
          }
          unawaited(
            _finish(
              CallOutcome.failed,
              notice: 'Disconnected: ${e.reason?.name ?? 'unknown'}',
              failed: true,
            ),
          );
        }
      })
      ..on<ParticipantConnectedEvent>((e) async {
        await installPeerKey(e.participant);
        if (identical(_room, room)) _checkConnected();
      })
      ..on<ParticipantDisconnectedEvent>((e) {
        // A 1:1 call ends when the other side leaves, even if their hang-up
        // signal is lost (crash, network).
        final c = _active;
        if (!identical(_room, room) || c == null) return;
        if (bareJidOfIdentity(e.participant.identity) != c.peerJid) return;
        final stillIn = room.remoteParticipants.values.any(
          (p) => bareJidOfIdentity(p.identity) == c.peerJid,
        );
        if (!stillIn && c.phase == CallPhase.connected) {
          unawaited(_finish(CallOutcome.answered, notice: 'Call ended'));
        }
      })
      ..on<TrackSubscribedEvent>((e) async {
        // LiveKit attaches no decryptor to a track published without
        // encryption, so it would play in clear. In an encrypted call such
        // a track is refused.
        if (keyProvider != null &&
            e.publication.encryptionType == EncryptionType.kNone) {
          await e.publication.unsubscribe();
          if (identical(_room, room)) {
            _warn('Refused unencrypted media from ${e.participant.identity}');
          }
        }
      });

    try {
      if (keyProvider != null) {
        // Our key goes in before connecting, so nothing is ever sent clear.
        await SkylarE2ee.installKey(
          keyProvider,
          identity: identity,
          // Peers derive our seed from the account in our identity.
          seed: seeds.seedFor(
            callId: roomName,
            bareJid: bareJidOfIdentity(identity),
          ),
          callId: roomName,
        );
      }
      await room.connect(pass.url, pass.token);
      if (!current()) {
        await _disposeRoom(room, keyProvider);
        return false;
      }
      for (final p in room.remoteParticipants.values) {
        await installPeerKey(p);
      }
      // A missing or refused device (e.g. a Mac mini has no camera) must not
      // fail the call: it goes on without it, and the user is told.
      final missing = <String>[];
      if (publishMedia) {
        try {
          await room.localParticipant?.setMicrophoneEnabled(true);
        } catch (e) {
          missing.add('microphone ($e)');
        }
        if (call.video) {
          try {
            await room.localParticipant?.setCameraEnabled(true);
          } catch (e) {
            missing.add('camera ($e)');
          }
        }
      }
      if (!current()) {
        await _disposeRoom(room, keyProvider);
        return false;
      }
      final now = _active;
      if (now == null) return false;
      state = now.copyWith(
        room: room,
        encrypted: keyProvider != null,
        warning: missing.isEmpty ? null : 'No ${missing.join(' and ')}',
      );
      _checkConnected();
      return true;
    } catch (e) {
      return fail('Could not connect the call: $e');
    }
  }

  /// Runs a device toggle, turning a failure (no such device, permission
  /// refused) into a call warning instead of an unhandled error.
  Future<void> _toggleDevice(
    String device,
    Future<void> Function(LocalParticipant p) toggle,
  ) async {
    final participant = _room?.localParticipant;
    if (participant == null) return;
    try {
      await toggle(participant);
    } catch (e) {
      _warn('Could not use $device: $e');
    }
  }

  Future<void> _teardownRoom() async {
    final room = _room;
    final keyProvider = _keyProvider;
    _room = null;
    _keyProvider = null;
    await _listener?.dispose();
    _listener = null;
    await _disposeRoom(room, keyProvider);
  }

  /// Leaves and disposes [room] and its key provider, if any.
  Future<void> _disposeRoom(Room? room, BaseKeyProvider? keyProvider) async {
    if (identical(_room, room)) {
      _room = null;
      _keyProvider = null;
    }
    try {
      if (room != null) {
        await room.disconnect();
        await room.dispose();
      }
    } finally {
      await keyProvider?.keyProvider.dispose();
    }
  }
}
