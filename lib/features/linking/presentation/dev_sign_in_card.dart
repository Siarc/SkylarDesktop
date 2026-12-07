import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/config/dev_config.dart';
import '../../xmpp/xmpp_controller.dart';
import '../application/linking_controller.dart';
import '../data/linking_service.dart';

/// Debug builds only: sign in straight to the dev XMPP server with an
/// account and password, standing in for phone linking until the phone app
/// can link devices. Not localized on purpose.
class DevSignInCard extends ConsumerStatefulWidget {
  const DevSignInCard({super.key});

  @override
  ConsumerState<DevSignInCard> createState() => _DevSignInCardState();
}

class _DevSignInCardState extends ConsumerState<DevSignInCard> {
  final _user = TextEditingController(text: 'alice');
  final _password = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _user.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _signIn() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final jid = await ref
          .read(xmppControllerProvider.notifier)
          .signIn(username: _user.text.trim(), password: _password.text);
      ref
          .read(linkingControllerProvider.notifier)
          .completeWithDevAccount(
            LinkedDevice(deviceId: jid, deviceName: jid.split('/').first),
          );
    } on StateError catch (e) {
      if (mounted) setState(() => _error = e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(24, 20, 24, 24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.orange.withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: const Text(
                    'DEV',
                    style: TextStyle(
                      color: Colors.orange,
                      fontSize: 11,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 0.8,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Text('Developer sign-in', style: theme.textTheme.titleMedium),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              'Server ${DevConfig.xmppHost}:${DevConfig.xmppPort} · domain '
              '${DevConfig.xmppDomain}'
              '${DevConfig.xmppAllowPlaintext ? ' · plaintext' : ''}',
              style: theme.textTheme.bodySmall,
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _user,
                    enabled: !_busy,
                    decoration: InputDecoration(
                      labelText: 'Account',
                      suffixText: '@${DevConfig.xmppDomain}',
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: TextField(
                    controller: _password,
                    enabled: !_busy,
                    obscureText: true,
                    decoration: const InputDecoration(labelText: 'Password'),
                    onSubmitted: (_) => _busy ? null : _signIn(),
                  ),
                ),
                const SizedBox(width: 12),
                FilledButton(
                  onPressed: _busy ? null : _signIn,
                  child: _busy
                      ? const SizedBox.square(
                          dimension: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Text('Sign in'),
                ),
              ],
            ),
            if (_error case final error?) ...[
              const SizedBox(height: 12),
              Text(error, style: TextStyle(color: theme.colorScheme.error)),
            ],
          ],
        ),
      ),
    );
  }
}
