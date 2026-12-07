import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/theme/app_theme.dart';
import '../../../l10n/generated/app_localizations.dart';
import '../../chats/data/xmpp_chat_repository.dart';
import '../../chats/presentation/widgets.dart';
import '../application/call_controller.dart';
import '../domain/call_record.dart';
import 'call_overlay.dart' show formatCallDuration;

/// The Calls tab: call history, newest first, with call-back buttons.
class CallsPage extends ConsumerWidget {
  const CallsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final surfaces = context.surfaces;
    final history = ref.watch(callHistoryProvider);

    return ColoredBox(
      color: surfaces.canvas,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: EdgeInsets.fromLTRB(24, macTitlebarInset + 12, 12, 12),
            decoration: BoxDecoration(
              color: surfaces.panel,
              border: Border(bottom: BorderSide(color: surfaces.border)),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(l10n.navCalls, style: theme.textTheme.titleLarge),
                ),
                if (history.isNotEmpty)
                  TextButton(
                    onPressed: ref.read(callHistoryProvider.notifier).clear,
                    child: Text(l10n.callsClear),
                  ),
              ],
            ),
          ),
          Expanded(
            child: history.isEmpty
                ? const _Empty()
                : ListView.separated(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    itemCount: history.length,
                    separatorBuilder: (_, _) =>
                        Divider(height: 1, indent: 80, color: surfaces.border),
                    itemBuilder: (context, i) => _CallRow(record: history[i]),
                  ),
          ),
        ],
      ),
    );
  }
}

class _Empty extends StatelessWidget {
  const _Empty();

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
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
            child: Icon(
              Icons.call_outlined,
              size: 32,
              color: theme.colorScheme.primary,
            ),
          ),
          const SizedBox(height: 16),
          Text(l10n.callsEmpty, style: theme.textTheme.titleLarge),
          const SizedBox(height: 6),
          Text(
            l10n.callsEmptyHint,
            style: TextStyle(color: context.surfaces.muted),
          ),
        ],
      ),
    );
  }
}

class _CallRow extends ConsumerWidget {
  const _CallRow({required this.record});

  final CallRecord record;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final surfaces = context.surfaces;
    final locale = Localizations.localeOf(context).toLanguageTag();
    final name = XmppChatRepository.displayName(record.peerJid);
    final controller = ref.read(callControllerProvider.notifier);
    final incoming = record.direction == CallDirection.incoming;
    final bad = switch (record.outcome) {
      CallOutcome.answered || CallOutcome.cancelled => false,
      _ => true,
    };

    final outcome = switch (record.outcome) {
      CallOutcome.answered => incoming ? l10n.callIncoming : l10n.callOutgoing,
      CallOutcome.missed => l10n.callMissed,
      CallOutcome.declined => l10n.callDeclined,
      CallOutcome.noAnswer => l10n.callNoAnswer,
      CallOutcome.busy => l10n.callBusy,
      CallOutcome.cancelled => l10n.callCancelled,
      CallOutcome.failed => l10n.callFailed,
    };
    final duration = record.duration;
    final detail = [
      outcome,
      if (duration != null) formatCallDuration(duration),
      formatChatTime(record.startedAt, locale),
    ].join(' · ');

    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 4),
      leading: ChatAvatar(title: name, radius: 22),
      title: Text(
        name,
        style: theme.textTheme.titleMedium?.copyWith(
          color: record.missed ? SkylarColors.danger : null,
        ),
      ),
      subtitle: Row(
        children: [
          Icon(
            incoming ? Icons.call_received_rounded : Icons.call_made_rounded,
            size: 16,
            color: bad ? SkylarColors.danger : SkylarColors.online,
          ),
          const SizedBox(width: 4),
          Icon(
            record.video ? Icons.videocam_outlined : Icons.call_outlined,
            size: 14,
            color: surfaces.muted,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              detail,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: surfaces.muted),
            ),
          ),
        ],
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: '${l10n.callVoice} · $name',
            icon: const Icon(Icons.call_outlined),
            onPressed: () => controller.startCall(record.peerJid, video: false),
          ),
          IconButton(
            tooltip: '${l10n.callVideo} · $name',
            icon: const Icon(Icons.videocam_outlined),
            onPressed: () => controller.startCall(record.peerJid, video: true),
          ),
        ],
      ),
    );
  }
}
