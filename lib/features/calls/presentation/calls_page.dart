import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:livekit_client/livekit_client.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/config/dev_config.dart';
import '../../../core/theme/app_theme.dart';
import '../../../l10n/generated/app_localizations.dart';
import '../../chats/presentation/widgets.dart';
import '../application/call_controller.dart';

class CallsPage extends ConsumerStatefulWidget {
  const CallsPage({super.key, this.room});

  /// Room to join right away (from a chat's call button).
  final String? room;

  @override
  ConsumerState<CallsPage> createState() => _CallsPageState();
}

class _CallsPageState extends ConsumerState<CallsPage> {
  @override
  void initState() {
    super.initState();
    _autoJoin();
  }

  @override
  void didUpdateWidget(CallsPage old) {
    super.didUpdateWidget(old);
    if (old.room != widget.room) _autoJoin();
  }

  void _autoJoin() {
    final room = widget.room;
    if (room == null || !DevConfig.livekitConfigured) return;
    final state = ref.read(callControllerProvider);
    final already = switch (state) {
      CallInRoom(:final roomName) ||
      CallJoining(:final roomName) => roomName == room,
      _ => false,
    };
    if (!already) {
      Future.microtask(
        () => ref.read(callControllerProvider.notifier).join(room),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!DevConfig.livekitConfigured) return const _NotConfigured();
    return switch (ref.watch(callControllerProvider)) {
      CallInRoom(
        :final roomName,
        :final room,
        :final joinedAt,
        :final encrypted,
        :final warning,
      ) =>
        _Stage(
          roomName: roomName,
          room: room,
          joinedAt: joinedAt,
          encrypted: encrypted,
          warning: warning,
        ),
      final state => _Lobby(state: state, initialRoom: widget.room),
    };
  }
}

class _NotConfigured extends StatelessWidget {
  const _NotConfigured();

  @override
  Widget build(BuildContext context) {
    return _CenteredMessage(
      icon: Icons.call_outlined,
      title: AppLocalizations.of(context).navCalls,
      body: AppLocalizations.of(context).callsComingSoon,
    );
  }
}

class _CenteredMessage extends StatelessWidget {
  const _CenteredMessage({
    required this.icon,
    required this.title,
    required this.body,
  });

  final IconData icon;
  final String title;
  final String body;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 72,
            height: 72,
            decoration: BoxDecoration(
              color: theme.colorScheme.primary.withValues(alpha: 0.12),
              shape: BoxShape.circle,
            ),
            child: Icon(icon, size: 32, color: theme.colorScheme.primary),
          ),
          const SizedBox(height: 16),
          Text(title, style: theme.textTheme.titleLarge),
          const SizedBox(height: 6),
          Text(body, style: TextStyle(color: context.surfaces.muted)),
        ],
      ),
    );
  }
}

/// Pick or type a room. Dev stage: everyone who enters the same name lands in
/// the same room. Developer-facing strings are not localized on purpose.
class _Lobby extends ConsumerStatefulWidget {
  const _Lobby({required this.state, this.initialRoom});

  final CallState state;
  final String? initialRoom;

  @override
  ConsumerState<_Lobby> createState() => _LobbyState();
}

class _LobbyState extends ConsumerState<_Lobby> {
  late final _room = TextEditingController(
    text: widget.initialRoom ?? 'skylar-test',
  );

  @override
  void dispose() {
    _room.dispose();
    super.dispose();
  }

  void _join() {
    final name = _room.text.trim();
    if (name.isNotEmpty) {
      ref.read(callControllerProvider.notifier).join(name);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final surfaces = context.surfaces;
    final joining = widget.state is CallJoining;

    return ColoredBox(
      color: surfaces.canvas,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: Card(
            margin: const EdgeInsets.all(24),
            child: Padding(
              padding: const EdgeInsets.all(28),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        width: 48,
                        height: 48,
                        decoration: BoxDecoration(
                          gradient: SkylarColors.brandGradient,
                          borderRadius: BorderRadius.circular(SkylarRadius.md),
                        ),
                        child: const Icon(
                          Icons.videocam_rounded,
                          color: Colors.white,
                        ),
                      ),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Test room',
                              style: theme.textTheme.titleLarge,
                            ),
                            Text(
                              DevConfig.livekitUrl ?? '',
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: surfaces.muted,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 24),
                  TextField(
                    controller: _room,
                    enabled: !joining,
                    decoration: const InputDecoration(
                      labelText: 'Room name',
                      prefixIcon: Icon(Icons.meeting_room_outlined, size: 20),
                    ),
                    onSubmitted: (_) => joining ? null : _join(),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Icon(
                        Icons.info_outline_rounded,
                        size: 14,
                        color: surfaces.muted,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          'Encrypted with 256-bit keys, but the keys are '
                          'still dev keys anyone could compute; real keys '
                          'arrive with call invites. Anyone using the same '
                          'room name joins this call.',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: surfaces.muted,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 20),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      icon: joining
                          ? const SizedBox.square(
                              dimension: 16,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : const Icon(Icons.call_rounded),
                      label: Text(l10n.callJoin),
                      onPressed: joining ? null : _join,
                    ),
                  ),
                  if (widget.state case CallFailed(:final message)) ...[
                    const SizedBox(height: 14),
                    Text(
                      message,
                      style: const TextStyle(color: SkylarColors.danger),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _Stage extends ConsumerWidget {
  const _Stage({
    required this.roomName,
    required this.room,
    required this.joinedAt,
    required this.encrypted,
    this.warning,
  });

  final String roomName;
  final Room room;
  final DateTime joinedAt;
  final bool encrypted;
  final String? warning;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final controller = ref.read(callControllerProvider.notifier);
    final stage = context.surfaces.stage;

    return ColoredBox(
      color: stage,
      child: ListenableBuilder(
        listenable: room,
        builder: (context, _) {
          final local = room.localParticipant;
          final participants = <Participant>[
            ...room.remoteParticipants.values,
            ?local,
          ];
          final micOn = local?.isMicrophoneEnabled() ?? false;
          final camOn = local?.isCameraEnabled() ?? false;

          return Stack(
            children: [
              Column(
                children: [
                  Padding(
                    padding: EdgeInsets.fromLTRB(
                      24,
                      macTitlebarInset + 14,
                      24,
                      8,
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                roomName,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 18,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Row(
                                children: [
                                  _ElapsedTime(since: joinedAt),
                                  Text(
                                    '  ·  ${l10n.callParticipants(participants.length)}',
                                    style: const TextStyle(
                                      color: Colors.white60,
                                      fontSize: 13,
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                        if (room.remoteParticipants.isEmpty) ...[
                          _Badge(
                            icon: Icons.hourglass_top_rounded,
                            text: l10n.callWaiting,
                          ),
                          const SizedBox(width: 8),
                        ],
                        _Badge(
                          icon: encrypted
                              ? Icons.lock_rounded
                              : Icons.lock_open_rounded,
                          text: encrypted
                              ? 'End-to-end encrypted (dev keys)'
                              : 'Not encrypted',
                        ),
                      ],
                    ),
                  ),
                  if (warning case final message?)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 24),
                      child: Align(
                        alignment: AlignmentDirectional.centerStart,
                        child: _Badge(
                          icon: Icons.warning_amber_rounded,
                          text: message,
                        ),
                      ),
                    ),
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(20, 8, 20, 100),
                      child: _Grid(
                        participants: participants,
                        local: local,
                        you: l10n.callYou,
                      ),
                    ),
                  ),
                ],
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
                        onPressed: () => controller.setMicrophone(!micOn),
                      ),
                      _RoundButton(
                        tooltip: camOn ? l10n.callCameraOff : l10n.callCameraOn,
                        icon: camOn
                            ? Icons.videocam_rounded
                            : Icons.videocam_off_rounded,
                        active: camOn,
                        onPressed: () => controller.setCamera(!camOn),
                      ),
                      const SizedBox(width: 8),
                      FilledButton.icon(
                        style: FilledButton.styleFrom(
                          backgroundColor: SkylarColors.danger,
                          foregroundColor: Colors.white,
                          minimumSize: const Size(0, 48),
                          shape: const StadiumBorder(),
                        ),
                        icon: const Icon(Icons.call_end_rounded),
                        label: Text(l10n.callLeave),
                        onPressed: controller.leave,
                      ),
                    ],
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// Tiles fill the stage: 1 → full, 2 → side by side, more → grid.
class _Grid extends StatelessWidget {
  const _Grid({
    required this.participants,
    required this.local,
    required this.you,
  });

  final List<Participant> participants;
  final Participant? local;
  final String you;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final n = participants.length.clamp(1, 64);
        var columns = 1;
        while (columns * columns < n) {
          columns++;
        }
        if (n == 2 && constraints.maxWidth > constraints.maxHeight) {
          columns = 2;
        }
        final rows = (n / columns).ceil();
        const gap = 12.0;
        final w = (constraints.maxWidth - gap * (columns - 1)) / columns;
        final h = (constraints.maxHeight - gap * (rows - 1)) / rows;
        return Wrap(
          spacing: gap,
          runSpacing: gap,
          alignment: WrapAlignment.center,
          children: [
            for (final p in participants)
              SizedBox(
                width: w,
                height: h,
                child: _ParticipantTile(
                  participant: p,
                  isLocal: identical(p, local),
                  you: you,
                ),
              ),
          ],
        );
      },
    );
  }
}

class _ParticipantTile extends StatelessWidget {
  const _ParticipantTile({
    required this.participant,
    required this.isLocal,
    required this.you,
  });

  final Participant participant;
  final bool isLocal;
  final String you;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: participant,
      builder: (context, _) {
        VideoTrack? video;
        for (final pub in participant.videoTrackPublications) {
          final track = pub.track;
          if (track is VideoTrack && !pub.muted) {
            video = track;
            break;
          }
        }
        final name = participant.name.isNotEmpty
            ? participant.name
            : participant.identity.split('@').first;
        final speaking = participant.isSpeaking;

        return AnimatedContainer(
          duration: const Duration(milliseconds: 150),
          decoration: BoxDecoration(
            color: const Color(0xFF161A24),
            borderRadius: BorderRadius.circular(SkylarRadius.xl),
            border: Border.all(
              color: speaking ? SkylarColors.online : Colors.white10,
              width: speaking ? 2.5 : 1,
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (video != null)
                VideoTrackRenderer(
                  video,
                  fit: VideoViewFit.cover,
                  mirrorMode: isLocal
                      ? VideoViewMirrorMode.mirror
                      : VideoViewMirrorMode.off,
                )
              else
                Center(
                  child: Container(
                    padding: const EdgeInsets.all(4),
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: speaking
                            ? SkylarColors.online
                            : Colors.transparent,
                        width: 3,
                      ),
                    ),
                    child: ChatAvatar(title: name, radius: 40),
                  ),
                ),
              PositionedDirectional(
                start: 12,
                bottom: 12,
                child: _Badge(
                  icon: participant.isMuted
                      ? Icons.mic_off_rounded
                      : Icons.mic_rounded,
                  text: isLocal ? '$name ($you)' : name,
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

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
          Text(
            text,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 12.5,
              fontWeight: FontWeight.w500,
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
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Material(
        color: active ? const Color(0xFF2B3142) : SkylarColors.danger,
        shape: const CircleBorder(),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onPressed,
          child: SizedBox.square(
            dimension: 48,
            child: Icon(icon, color: Colors.white),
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
  late final Timer _timer = Timer.periodic(
    const Duration(seconds: 1),
    (_) => setState(() {}),
  );

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final d = DateTime.now().difference(widget.since);
    String two(int v) => v.toString().padLeft(2, '0');
    final text = d.inHours > 0
        ? '${d.inHours}:${two(d.inMinutes % 60)}:${two(d.inSeconds % 60)}'
        : '${two(d.inMinutes)}:${two(d.inSeconds % 60)}';
    return Text(
      text,
      style: const TextStyle(
        color: Colors.white60,
        fontSize: 13,
        fontFeatures: [FontFeature.tabularFigures()],
      ),
    );
  }
}
