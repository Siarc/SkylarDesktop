import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../../xmpp/xmpp_controller.dart';

/// Debug-only view of the XMPP connection: status, ping, a plain test
/// message and the connection log. Not localized on purpose.
class DevServerPanel extends ConsumerStatefulWidget {
  const DevServerPanel({super.key});

  @override
  ConsumerState<DevServerPanel> createState() => _DevServerPanelState();
}

class _DevServerPanelState extends ConsumerState<DevServerPanel> {
  final _to = TextEditingController(text: 'bob@localhost');
  final _body = TextEditingController(text: 'Hello from Skylar desktop');

  @override
  void dispose() {
    _to.dispose();
    _body.dispose();
    super.dispose();
  }

  Future<void> _ping() async {
    try {
      await ref.read(xmppControllerProvider.notifier).ping();
    } catch (e) {
      ref.read(xmppLogProvider.notifier).add('Ping failed: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final state = ref.watch(xmppControllerProvider);
    final log = ref.watch(xmppLogProvider);
    final online = state is XmppOnline;

    final (String status, Color color) = switch (state) {
      XmppOnline(:final boundJid, :final unstable?) => (
        'Online as $boundJid, unstable: $unstable',
        Colors.orange,
      ),
      XmppOnline(:final boundJid) => ('Online as $boundJid', Colors.green),
      XmppConnecting(:final reconnecting, :final lastError) => (
        [reconnecting ? 'Reconnecting…' : 'Connecting…', ?lastError].join(' '),
        Colors.orange,
      ),
      XmppAuthFailed(:final message) => (
        'Credentials rejected: $message',
        theme.colorScheme.error,
      ),
      XmppFailed(:final message) => (message, theme.colorScheme.error),
      XmppOffline() => ('Not signed in', theme.colorScheme.outline),
    };

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Dev server (XMPP)', style: theme.textTheme.titleSmall),
        const SizedBox(height: 8),
        Row(
          children: [
            Icon(Icons.circle, size: 10, color: color),
            const SizedBox(width: 8),
            Expanded(child: Text(status)),
            TextButton(
              onPressed: online ? _ping : null,
              child: const Text('Ping'),
            ),
            TextButton(
              onPressed: state is XmppOnline || state is XmppConnecting
                  ? () =>
                        ref.read(xmppControllerProvider.notifier).reconnectNow()
                  : null,
              child: const Text('Reconnect'),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            SizedBox(
              width: 170,
              child: TextField(
                controller: _to,
                decoration: const InputDecoration(labelText: 'To'),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: TextField(
                controller: _body,
                decoration: const InputDecoration(
                  labelText: 'Plain-text test message',
                ),
              ),
            ),
            const SizedBox(width: 8),
            IconButton(
              tooltip: 'Send',
              icon: const Icon(Icons.send),
              onPressed: online
                  ? () => ref
                        .read(xmppControllerProvider.notifier)
                        .sendTestMessage(to: _to.text.trim(), body: _body.text)
                  : null,
            ),
          ],
        ),
        const SizedBox(height: 12),
        Container(
          height: 180,
          width: double.infinity,
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            color: theme.colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(8),
          ),
          child: ListView(
            reverse: true,
            children: [
              for (final entry in log.reversed)
                Text(
                  '${DateFormat.Hms().format(entry.time)}  ${entry.text}',
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontFamily: 'monospace',
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}
