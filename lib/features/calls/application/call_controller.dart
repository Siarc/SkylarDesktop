import 'dart:async';
import 'dart:math';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:livekit_client/livekit_client.dart';

import '../../../core/config/dev_config.dart';
import '../../xmpp/xmpp_controller.dart';
import '../data/dev_call_seeds.dart';
import '../data/dev_livekit_token.dart';
import '../data/skylar_e2ee.dart';

sealed class CallState {
  const CallState();
}

class CallIdle extends CallState {
  const CallIdle();
}

class CallJoining extends CallState {
  const CallJoining(this.roomName);
  final String roomName;
}

class CallInRoom extends CallState {
  const CallInRoom(
    this.roomName,
    this.room,
    this.joinedAt, {
    required this.encrypted,
    this.warning,
  });
  final String roomName;
  final DateTime joinedAt;

  /// End-to-end encrypted with 256-bit keys.
  final bool encrypted;

  /// A problem during the call, e.g. a peer whose media was refused.
  final String? warning;

  CallInRoom withWarning(String message) => CallInRoom(
    roomName,
    room,
    joinedAt,
    encrypted: encrypted,
    warning: message,
  );

  /// A ChangeNotifier: listen to it for participant and track changes.
  final Room room;
}

class CallFailed extends CallState {
  const CallFailed(this.message);
  final String message;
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

/// Whether joining a call turns on microphone and camera. Integration tests
/// set it to false to avoid the OS permission prompts.
final callPublishMediaProvider = Provider<bool>((ref) => true);

/// Room name for a 1:1 call: the same for both people, whoever calls.
/// Stand-in for the blueprint's call setup (calls.skylar), which hands out
/// a random room per call.
String directCallRoom(String a, String b) {
  String local(String jid) =>
      jid.split('/').first.split('@').first.toLowerCase();
  final pair = [local(a), local(b)]..sort();
  return 'dm-${pair.join('-')}';
}

/// LiveKit calls with end-to-end encryption configured like Android (see
/// [SkylarE2ee]). No ringing yet; joins with a token the app signs itself
/// from [DevConfig] (see [mintDevLivekitToken]), and takes seeds from
/// [callSeedSourceProvider].
class CallController extends Notifier<CallState> {
  Room? _room;
  EventsListener<RoomEvent>? _listener;

  /// Native key provider of the current call. LiveKit does not dispose it,
  /// so we do, to drop the keys it holds when the call ends.
  BaseKeyProvider? _keyProvider;

  /// Bumped by every join and leave. A join that finds it changed after an
  /// await has been superseded and must not touch state.
  int _generation = 0;

  @override
  CallState build() {
    ref.onDispose(() {
      _generation++;
      unawaited(_cleanup());
    });
    return const CallIdle();
  }

  /// Identity in the room: the XMPP account when signed in, else a random
  /// desktop id.
  String _account() => switch (ref.read(xmppControllerProvider)) {
    XmppOnline(:final account) => account,
    _ => 'desktop-${Random().nextInt(1 << 32).toRadixString(16)}@local',
  };

  /// [publish] turns on microphone and camera after joining; defaults to
  /// [callPublishMediaProvider].
  Future<void> join(String roomName, {bool? publish}) async {
    final generation = ++_generation;
    bool current() => generation == _generation;

    final bool publishMedia = publish ?? ref.read(callPublishMediaProvider);
    final url = DevConfig.livekitUrl;
    final key = DevConfig.livekitApiKey;
    final secret = DevConfig.livekitApiSecret;
    if (url == null || key == null || secret == null) {
      state = const CallFailed('LiveKit is not configured (config/dev.json)');
      return;
    }
    await _cleanup();
    if (!current()) return;
    state = CallJoining(roomName);

    final account = _account();
    final identity = livekitIdentity(account);
    final token = mintDevLivekitToken(
      apiKey: key,
      apiSecret: secret,
      room: roomName,
      identity: identity,
      name: account.split('@').first,
    );

    BaseKeyProvider? keyProvider;
    if (ref.read(callEncryptionProvider)) {
      try {
        keyProvider = await SkylarE2ee.createKeyProvider();
      } catch (e) {
        // Fail closed: never fall back to an unencrypted or 128-bit call.
        if (current()) {
          state = CallFailed(
            'Encrypted calls (256-bit) are not supported on this platform '
            'yet: $e',
          );
        }
        return;
      }
      if (!current()) {
        await keyProvider.keyProvider.dispose();
        return;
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
        final s = state;
        if (identical(_room, room) && s is CallInRoom) {
          state = s.withWarning(
            'Could not set up encryption for ${p.identity}: $e',
          );
        }
      }
    }

    _listener = room.createListener()
      ..on<RoomDisconnectedEvent>((e) {
        if (identical(_room, room)) {
          state = CallFailed('Disconnected: ${e.reason?.name ?? 'unknown'}');
          unawaited(_cleanup());
        }
      })
      ..on<ParticipantConnectedEvent>((e) => installPeerKey(e.participant))
      ..on<TrackSubscribedEvent>((e) async {
        // LiveKit attaches no decryptor to a track published without
        // encryption, so it would play in clear. In an encrypted call such
        // a track is refused.
        if (keyProvider != null &&
            e.publication.encryptionType == EncryptionType.kNone) {
          await e.publication.unsubscribe();
          final s = state;
          if (identical(_room, room) && s is CallInRoom) {
            state = s.withWarning(
              'Refused unencrypted media from ${e.participant.identity}',
            );
          }
        }
      });

    try {
      if (keyProvider != null) {
        // Our key goes in before connecting, so nothing is ever sent clear.
        await SkylarE2ee.installKey(
          keyProvider,
          identity: identity,
          seed: seeds.seedFor(callId: roomName, bareJid: account),
          callId: roomName,
        );
      }
      await room.connect(url, token);
      if (!current()) return await _dispose(room, keyProvider);
      for (final p in room.remoteParticipants.values) {
        await installPeerKey(p);
      }
      // Microphone first: it is the one most likely to be refused, and the
      // room stays usable without a camera.
      if (publishMedia) {
        await room.localParticipant?.setMicrophoneEnabled(true);
        await room.localParticipant?.setCameraEnabled(true);
      }
      if (!current()) return await _dispose(room, keyProvider);
      state = CallInRoom(
        roomName,
        room,
        DateTime.now(),
        encrypted: keyProvider != null,
      );
    } catch (e) {
      if (current()) {
        await _cleanup();
        state = CallFailed('Could not join "$roomName": $e');
      } else {
        await _dispose(room, keyProvider);
      }
    }
  }

  Future<void> setMicrophone(bool on) async =>
      _room?.localParticipant?.setMicrophoneEnabled(on);

  Future<void> setCamera(bool on) async =>
      _room?.localParticipant?.setCameraEnabled(on);

  Future<void> leave() async {
    _generation++;
    await _cleanup();
    state = const CallIdle();
  }

  Future<void> _cleanup() async {
    final room = _room;
    final keyProvider = _keyProvider;
    _room = null;
    _keyProvider = null;
    await _listener?.dispose();
    _listener = null;
    await _dispose(room, keyProvider);
  }

  /// Leaves and disposes [room] and its key provider, if any.
  Future<void> _dispose(Room? room, BaseKeyProvider? keyProvider) async {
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
