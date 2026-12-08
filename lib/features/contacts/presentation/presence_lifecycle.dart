import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../application/own_presence.dart';

/// Feeds [OwnPresence]: the app going to the background or coming back
/// (AppLifecycleListener), and mouse or keyboard input for the idle timer.
///
/// On desktop, `resumed` means the window has focus, `inactive` that it is
/// visible without focus, `hidden` that it is minimized or on another
/// space. Only `hidden` and `paused` count as background.
class PresenceLifecycle extends ConsumerStatefulWidget {
  const PresenceLifecycle({super.key, required this.child});

  final Widget child;

  @override
  ConsumerState<PresenceLifecycle> createState() => _PresenceLifecycleState();
}

class _PresenceLifecycleState extends ConsumerState<PresenceLifecycle> {
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onStateChange: _onState);
    HardwareKeyboard.instance.addHandler(_onKey);
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onKey);
    _lifecycle.dispose();
    super.dispose();
  }

  OwnPresence get _presence => ref.read(ownPresenceProvider.notifier);

  void _onState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
      case AppLifecycleState.inactive:
        _presence.setForeground(true);
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
        _presence.setForeground(false);
    }
  }

  bool _onKey(KeyEvent _) {
    _presence.noteInput();
    return false;
  }

  @override
  Widget build(BuildContext context) {
    // Keeps the presence controller alive while the app is open.
    ref.watch(ownPresenceProvider);
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (_) => _presence.noteInput(),
      onPointerHover: (_) => _presence.noteInput(),
      onPointerSignal: (_) => _presence.noteInput(),
      child: widget.child,
    );
  }
}
