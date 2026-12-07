import 'dart:async';
import 'dart:math';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:livekit_client/livekit_client.dart';

import '../../../core/config/dev_config.dart';
import '../../xmpp/xmpp_controller.dart';
import '../data/dev_livekit_token.dart';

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
  const CallInRoom(this.roomName, this.room, this.joinedAt);
  final String roomName;
  final DateTime joinedAt;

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

/// LiveKit test room (no ringing, no call encryption yet). Joins with a token
/// the app signs itself from [DevConfig]; see [mintDevLivekitToken].
class CallController extends Notifier<CallState> {
  Room? _room;
  EventsListener<RoomEvent>? _listener;

  @override
  CallState build() {
    ref.onDispose(() => unawaited(_cleanup()));
    return const CallIdle();
  }

  /// Identity in the room: the XMPP account when signed in, else a random
  /// desktop id.
  String _identity() => switch (ref.read(xmppControllerProvider)) {
    XmppOnline(:final account) => account,
    _ => 'desktop-${Random().nextInt(1 << 32).toRadixString(16)}',
  };

  /// [publish] turns on microphone and camera after joining; defaults to
  /// [callPublishMediaProvider].
  Future<void> join(String roomName, {bool? publish}) async {
    final bool publishMedia = publish ?? ref.read(callPublishMediaProvider);
    final url = DevConfig.livekitUrl;
    final key = DevConfig.livekitApiKey;
    final secret = DevConfig.livekitApiSecret;
    if (url == null || key == null || secret == null) {
      state = const CallFailed('LiveKit is not configured (config/dev.json)');
      return;
    }
    await _cleanup();
    state = CallJoining(roomName);

    final identity = _identity();
    final token = mintDevLivekitToken(
      apiKey: key,
      apiSecret: secret,
      room: roomName,
      identity: identity,
      name: identity.split('@').first,
    );

    final room = _room = Room(
      roomOptions: const RoomOptions(adaptiveStream: true, dynacast: true),
    );
    _listener = room.createListener()
      ..on<RoomDisconnectedEvent>((e) {
        if (identical(_room, room)) {
          state = CallFailed('Disconnected: ${e.reason?.name ?? 'unknown'}');
          unawaited(_cleanup());
        }
      });

    try {
      await room.connect(url, token);
      // Microphone first: it is the one most likely to be refused, and the
      // room stays usable without a camera.
      if (publishMedia) {
        await room.localParticipant?.setMicrophoneEnabled(true);
        await room.localParticipant?.setCameraEnabled(true);
      }
      state = CallInRoom(roomName, room, DateTime.now());
    } catch (e) {
      await _cleanup();
      state = CallFailed('Could not join "$roomName": $e');
    }
  }

  Future<void> setMicrophone(bool on) async =>
      _room?.localParticipant?.setMicrophoneEnabled(on);

  Future<void> setCamera(bool on) async =>
      _room?.localParticipant?.setCameraEnabled(on);

  Future<void> leave() async {
    await _cleanup();
    state = const CallIdle();
  }

  Future<void> _cleanup() async {
    final room = _room;
    _room = null;
    await _listener?.dispose();
    _listener = null;
    if (room != null) {
      await room.disconnect();
      await room.dispose();
    }
  }
}
