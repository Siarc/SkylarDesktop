import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:livekit_client/livekit_client.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/theme/app_theme.dart';
import '../../../l10n/generated/app_localizations.dart';
import '../../chats/data/xmpp_chat_repository.dart';
import '../../chats/presentation/widgets.dart';
import '../application/call_controller.dart';

/// Puts the call UI over [child]: the incoming-call card while ringing, and
/// the full call screen from "Calling…" until the call ends.
class CallOverlay extends ConsumerWidget {
  const CallOverlay({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(callControllerProvider);
    return Stack(
      fit: StackFit.expand,
      children: [
        child,
        switch (state) {
          CallIdle() => const SizedBox.shrink(),
          final CallIncoming incoming => _IncomingCall(call: incoming),
          final CallActive call => _CallScreen(call: call),
          final CallEnded ended => _EndedScreen(ended: ended),
        },
      ],
    );
  }
}

String _displayName(String jid) =>
    jid.isEmpty ? '?' : XmppChatRepository.displayName(jid);

// --- incoming ---------------------------------------------------------------

class _IncomingCall extends ConsumerWidget {
  const _IncomingCall({required this.call});

  final CallIncoming call;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final controller = ref.read(callControllerProvider.notifier);
    final name = _displayName(call.peerJid);

    return ColoredBox(
      color: Colors.black54,
      child: Center(
        child: Container(
          width: 380,
          padding: const EdgeInsets.fromLTRB(20, 32, 20, 24),
          decoration: BoxDecoration(
            color: context.surfaces.stage,
            borderRadius: BorderRadius.circular(SkylarRadius.xl),
            border: Border.all(color: Colors.white10),
            boxShadow: const [
              BoxShadow(
                color: Colors.black54,
                blurRadius: 40,
                offset: Offset(0, 16),
              ),
            ],
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              _PulsingAvatar(name: name, radius: 44),
              const SizedBox(height: 18),
              Text(
                name,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 22,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 4),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    call.video ? Icons.videocam_rounded : Icons.call_rounded,
                    size: 16,
                    color: Colors.white60,
                  ),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      call.video
                          ? l10n.callIncomingVideo
                          : l10n.callIncomingVoice,
                      style: const TextStyle(color: Colors.white60),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 28),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _LabeledRoundButton(
                    label: l10n.callDecline,
                    icon: Icons.call_end_rounded,
                    color: SkylarColors.danger,
                    onPressed: controller.decline,
                  ),
                  if (call.video)
                    _LabeledRoundButton(
                      label: l10n.callAnswerVoice,
                      icon: Icons.call_rounded,
                      color: SkylarColors.online,
                      onPressed: () => controller.accept(video: false),
                    ),
                  _LabeledRoundButton(
                    label: call.video ? l10n.callAnswerVideo : l10n.callAccept,
                    icon: call.video
                        ? Icons.videocam_rounded
                        : Icons.call_rounded,
                    color: SkylarColors.online,
                    onPressed: controller.accept,
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _LabeledRoundButton extends StatelessWidget {
  const _LabeledRoundButton({
    required this.label,
    required this.icon,
    required this.color,
    required this.onPressed,
  });

  final String label;
  final IconData icon;
  final Color color;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: label,
      excludeSemantics: true,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Tooltip(
            message: label,
            child: Material(
              color: color,
              shape: const CircleBorder(),
              child: InkWell(
                customBorder: const CircleBorder(),
                onTap: onPressed,
                child: SizedBox.square(
                  dimension: 56,
                  child: Icon(icon, color: Colors.white, size: 26),
                ),
              ),
            ),
          ),
          const SizedBox(height: 8),
          SizedBox(
            width: 104,
            child: Text(
              label,
              textAlign: TextAlign.center,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Colors.white70, fontSize: 12),
            ),
          ),
        ],
      ),
    );
  }
}

class _PulsingAvatar extends StatefulWidget {
  const _PulsingAvatar({required this.name, required this.radius});

  final String name;
  final double radius;

  @override
  State<_PulsingAvatar> createState() => _PulsingAvatarState();
}

class _PulsingAvatarState extends State<_PulsingAvatar>
    with SingleTickerProviderStateMixin {
  late final _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1400),
  )..repeat();

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final size = widget.radius * 2;
    return SizedBox.square(
      dimension: size + 40,
      child: AnimatedBuilder(
        animation: _pulse,
        builder: (context, child) {
          final t = _pulse.value;
          return Stack(
            alignment: Alignment.center,
            children: [
              Container(
                width: size + 40 * t,
                height: size + 40 * t,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: SkylarColors.online.withValues(alpha: 0.35 * (1 - t)),
                ),
              ),
              child!,
            ],
          );
        },
        child: ChatAvatar(title: widget.name, radius: widget.radius),
      ),
    );
  }
}

// --- active call ------------------------------------------------------------

class _CallScreen extends ConsumerWidget {
  const _CallScreen({required this.call});

  final CallActive call;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final room = call.room;
    return ColoredBox(
      color: context.surfaces.stage,
      child: room == null
          ? _CallLayout(call: call, room: null)
          : ListenableBuilder(
              listenable: room,
              builder: (context, _) => _CallLayout(call: call, room: room),
            ),
    );
  }
}

class _CallLayout extends ConsumerWidget {
  const _CallLayout({required this.call, required this.room});

  final CallActive call;
  final Room? room;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final controller = ref.read(callControllerProvider.notifier);
    final name = _displayName(call.peerJid);
    final local = room?.localParticipant;
    final remote = room?.remoteParticipants.values
        .where((p) => bareJidOfIdentity(p.identity) == call.peerJid)
        .firstOrNull;
    final micOn = local?.isMicrophoneEnabled() ?? false;
    final camOn = local?.isCameraEnabled() ?? false;

    final Widget status = switch (call.phase) {
      CallPhase.calling => Text(l10n.callCalling, style: _statusStyle),
      CallPhase.connecting => Text(l10n.callConnecting, style: _statusStyle),
      CallPhase.connected => _ElapsedTime(
        since: call.connectedAt ?? call.startedAt,
      ),
    };

    return Stack(
      children: [
        // The other person fills the screen: their video, or their avatar.
        Positioned.fill(
          child: remote != null && _videoOf(remote) != null
              ? _ParticipantVideo(participant: remote, mirror: false)
              : Center(
                  child: call.phase == CallPhase.connected
                      ? _SpeakingAvatar(
                          participant: remote,
                          name: name,
                          radius: 64,
                        )
                      : _PulsingAvatar(name: name, radius: 64),
                ),
        ),
        // Header: name, status, encryption.
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          child: Container(
            padding: EdgeInsets.fromLTRB(24, macTitlebarInset + 14, 24, 24),
            decoration: const BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Colors.black54, Colors.transparent],
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            name,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 20,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const SizedBox(height: 2),
                          status,
                        ],
                      ),
                    ),
                    if (room != null)
                      _Badge(
                        icon: call.encrypted
                            ? Icons.lock_rounded
                            : Icons.lock_open_rounded,
                        text: call.encrypted
                            ? l10n.callEncrypted
                            : l10n.callNotEncrypted,
                      ),
                  ],
                ),
                if (call.warning case final message?) ...[
                  const SizedBox(height: 8),
                  _Badge(icon: Icons.warning_amber_rounded, text: message),
                ],
              ],
            ),
          ),
        ),
        // Our own camera, small, when it is on.
        if (local != null && _videoOf(local) != null)
          PositionedDirectional(
            end: 20,
            bottom: 100,
            width: 220,
            height: 140,
            child: Container(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(SkylarRadius.lg),
                border: Border.all(color: Colors.white24),
              ),
              clipBehavior: Clip.antiAlias,
              child: _ParticipantVideo(participant: local, mirror: true),
            ),
          ),
        Positioned(
          left: 0,
          right: 0,
          bottom: 24,
          child: Center(
            child: _ControlBar(
              children: [
                _RoundButton(
                  tooltip: micOn ? l10n.callMute : l10n.callUnmute,
                  icon: micOn ? Icons.mic_rounded : Icons.mic_off_rounded,
                  active: micOn,
                  onPressed: local == null
                      ? null
                      : () => controller.setMicrophone(!micOn),
                ),
                _RoundButton(
                  tooltip: camOn ? l10n.callCameraOff : l10n.callCameraOn,
                  icon: camOn
                      ? Icons.videocam_rounded
                      : Icons.videocam_off_rounded,
                  active: camOn,
                  onPressed: local == null
                      ? null
                      : () => controller.setCamera(!camOn),
                ),
                const SizedBox(width: 8),
                Tooltip(
                  message: l10n.callHangUp,
                  child: FilledButton(
                    style: FilledButton.styleFrom(
                      backgroundColor: SkylarColors.danger,
                      foregroundColor: Colors.white,
                      minimumSize: const Size(72, 48),
                      shape: const StadiumBorder(),
                    ),
                    onPressed: controller.hangUp,
                    child: Semantics(
                      label: l10n.callHangUp,
                      child: const Icon(Icons.call_end_rounded),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

const _statusStyle = TextStyle(color: Colors.white70, fontSize: 14);

VideoTrack? _videoOf(Participant participant) {
  for (final pub in participant.videoTrackPublications) {
    final track = pub.track;
    if (track is VideoTrack && !pub.muted) return track;
  }
  return null;
}

class _ParticipantVideo extends StatelessWidget {
  const _ParticipantVideo({required this.participant, required this.mirror});

  final Participant participant;
  final bool mirror;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: participant,
      builder: (context, _) {
        final video = _videoOf(participant);
        if (video == null) return const SizedBox.shrink();
        return ColoredBox(
          color: Colors.black,
          child: VideoTrackRenderer(
            video,
            fit: VideoViewFit.cover,
            mirrorMode: mirror
                ? VideoViewMirrorMode.mirror
                : VideoViewMirrorMode.off,
          ),
        );
      },
    );
  }
}

/// The other person's avatar, ringed while they speak.
class _SpeakingAvatar extends StatelessWidget {
  const _SpeakingAvatar({
    required this.participant,
    required this.name,
    required this.radius,
  });

  final Participant? participant;
  final String name;
  final double radius;

  @override
  Widget build(BuildContext context) {
    Widget avatar(bool speaking) => AnimatedContainer(
      duration: const Duration(milliseconds: 150),
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(
          color: speaking ? SkylarColors.online : Colors.transparent,
          width: 3,
        ),
      ),
      child: ChatAvatar(title: name, radius: radius),
    );
    final p = participant;
    if (p == null) return avatar(false);
    return ListenableBuilder(
      listenable: p,
      builder: (context, _) => avatar(p.isSpeaking),
    );
  }
}

// --- ended ------------------------------------------------------------------

class _EndedScreen extends ConsumerWidget {
  const _EndedScreen({required this.ended});

  final CallEnded ended;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final peer = ended.peerJid;
    return GestureDetector(
      onTap: () => ref.read(callControllerProvider.notifier).hangUp(),
      child: ColoredBox(
        color: context.surfaces.stage,
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (peer != null) ...[
                ChatAvatar(title: _displayName(peer), radius: 56),
                const SizedBox(height: 18),
                Text(
                  _displayName(peer),
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 22,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 6),
              ],
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 480),
                child: Text(
                  ended.message,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: ended.failed ? SkylarColors.danger : Colors.white70,
                    fontSize: 15,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// --- shared bits ------------------------------------------------------------

class _Badge extends StatelessWidget {
  const _Badge({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(SkylarRadius.pill),
        border: Border.all(color: Colors.white10),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: Colors.white70),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              text,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 12.5,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ControlBar extends StatelessWidget {
  const _ControlBar({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: const Color(0xFF1B1F2B).withValues(alpha: 0.92),
        borderRadius: BorderRadius.circular(SkylarRadius.pill),
        border: Border.all(color: Colors.white10),
        boxShadow: const [
          BoxShadow(
            color: Colors.black54,
            blurRadius: 24,
            offset: Offset(0, 8),
          ),
        ],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final (i, child) in children.indexed) ...[
            if (i > 0) const SizedBox(width: 10),
            child,
          ],
        ],
      ),
    );
  }
}

class _RoundButton extends StatelessWidget {
  const _RoundButton({
    required this.tooltip,
    required this.icon,
    required this.active,
    required this.onPressed,
  });

  final String tooltip;
  final IconData icon;

  /// On (mic live, camera sending). Off is shown in red, like most call apps.
  final bool active;

  /// Null while not yet in the room.
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final enabled = onPressed != null;
    return Tooltip(
      message: tooltip,
      child: Material(
        color: !enabled
            ? const Color(0xFF2B3142).withValues(alpha: 0.5)
            : active
            ? const Color(0xFF2B3142)
            : SkylarColors.danger,
        shape: const CircleBorder(),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onPressed,
          child: SizedBox.square(
            dimension: 48,
            child: Icon(icon, color: enabled ? Colors.white : Colors.white38),
          ),
        ),
      ),
    );
  }
}

class _ElapsedTime extends StatefulWidget {
  const _ElapsedTime({required this.since});

  final DateTime since;

  @override
  State<_ElapsedTime> createState() => _ElapsedTimeState();
}

class _ElapsedTimeState extends State<_ElapsedTime> {
  late final Timer _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Text(
      formatCallDuration(DateTime.now().difference(widget.since)),
      style: _statusStyle.copyWith(
        fontFeatures: const [FontFeature.tabularFigures()],
      ),
    );
  }
}

/// `m:ss`, or `h:mm:ss` from an hour on.
String formatCallDuration(Duration d) {
  String two(int v) => v.toString().padLeft(2, '0');
  return d.inHours > 0
      ? '${d.inHours}:${two(d.inMinutes % 60)}:${two(d.inSeconds % 60)}'
      : '${d.inMinutes}:${two(d.inSeconds % 60)}';
}
