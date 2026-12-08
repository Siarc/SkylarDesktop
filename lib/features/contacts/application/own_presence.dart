import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../xmpp/xmpp_client.dart';
import '../../xmpp/xmpp_controller.dart';

/// Our own presence: available while the app is in front and used, away
/// when it is in the background or nobody touched it for [idleAfter].
///
/// XEP-0352 client state follows the window alone: inactive while it is
/// hidden or minimized, so the server can hold back non-urgent traffic
/// (presence, typing) while nobody can see it; active whenever it is shown,
/// even when idle, so an open chat keeps updating. [XmppController] keeps
/// the state across reconnects and sessions.
///
/// The XMPP session starts available; a new session (sign-in, or a
/// reconnect without resumption) gets "away" again when it applies.
final ownPresenceProvider = NotifierProvider<OwnPresence, bool>(
  OwnPresence.new,
);

/// What [OwnPresence] drives; the app's [XmppController] by default.
abstract interface class PresenceTarget {
  void setPresence(PresenceShow show);
  void setClientActive(bool active);
}

class _XmppPresenceTarget implements PresenceTarget {
  const _XmppPresenceTarget(this._xmpp);
  final XmppController _xmpp;

  @override
  void setPresence(PresenceShow show) => _xmpp.setPresence(show);

  @override
  void setClientActive(bool active) => _xmpp.setClientActive(active);
}

final presenceTargetProvider = Provider<PresenceTarget>(
  (ref) => _XmppPresenceTarget(ref.read(xmppControllerProvider.notifier)),
);

final presenceClockProvider = Provider<DateTime Function()>(
  (ref) => DateTime.now,
);

/// State: true while we count as active (available).
class OwnPresence extends Notifier<bool> {
  static const idleAfter = Duration(minutes: 5);

  bool _foreground = true;
  DateTime? _lastInput;
  Timer? _idleTimer;

  DateTime _now() => ref.read(presenceClockProvider)();

  @override
  bool build() {
    ref.onDispose(() => _idleTimer?.cancel());
    ref.listen(xmppControllerProvider, (previous, next) {
      if (next is XmppOnline && previous is! XmppOnline) {
        // A fresh session starts available; tell it if we are away.
        if (!state) _apply(force: true);
        _armIdleTimer();
      } else if (next is! XmppOnline && next is! XmppConnecting) {
        _idleTimer?.cancel();
        _idleTimer = null;
      }
    });
    return true;
  }

  /// The app window came to the front (true) or went to the background.
  void setForeground(bool foreground) {
    if (_foreground == foreground) return;
    _foreground = foreground;
    if (foreground) _lastInput = _now();
    ref.read(presenceTargetProvider).setClientActive(foreground);
    _update();
  }

  /// The user moved the mouse or typed.
  void noteInput() {
    _lastInput = _now();
    if (!state && _foreground) _update();
    if (_idleTimer == null) _armIdleTimer();
  }

  bool get _idle {
    final last = _lastInput;
    return last != null && _now().difference(last) >= idleAfter;
  }

  void _update() {
    final active = _foreground && !_idle;
    if (active == state) return;
    state = active;
    _apply();
    _armIdleTimer();
  }

  void _apply({bool force = false}) {
    final target = ref.read(presenceTargetProvider);
    try {
      target.setPresence(state ? PresenceShow.available : PresenceShow.away);
    } on StateError {
      // Not connected: the next session gets it on [XmppOnline].
    }
  }

  /// Checks for idleness while online and active.
  void _armIdleTimer() {
    _idleTimer?.cancel();
    _idleTimer = null;
    if (!state || ref.read(xmppControllerProvider) is! XmppOnline) return;
    final last = _lastInput ?? _now();
    _lastInput ??= last;
    final left = idleAfter - _now().difference(last);
    _idleTimer = Timer(left.isNegative ? Duration.zero : left, () {
      _idleTimer = null;
      if (_idle) {
        _update();
      } else {
        _armIdleTimer();
      }
    });
  }
}
