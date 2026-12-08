import 'package:flutter_riverpod/flutter_riverpod.dart';

enum CallDirection { outgoing, incoming }

/// How a call ended, from this device's point of view.
enum CallOutcome {
  /// Answered and talked.
  answered,

  /// Incoming, not answered here (rang out, or the caller gave up).
  missed,

  /// Declined, by us (incoming) or by the other side (outgoing).
  declined,

  /// Outgoing, not answered in time.
  noAnswer,

  /// Outgoing, the other side was in another call.
  busy,

  /// Outgoing, we hung up before an answer.
  cancelled,

  /// Could not be set up (no connection, LiveKit error, ...).
  failed,
}

/// One entry in the call history.
class CallRecord {
  const CallRecord({
    required this.callId,
    required this.peerJid,
    required this.direction,
    required this.video,
    required this.startedAt,
    required this.outcome,
    this.duration,
  });

  final String callId;

  /// The other person's bare JID.
  final String peerJid;
  final CallDirection direction;
  final bool video;
  final DateTime startedAt;
  final CallOutcome outcome;

  /// Talk time, for answered calls.
  final Duration? duration;

  bool get missed => outcome == CallOutcome.missed;
}

/// Calls made and received, newest first.
///
/// In memory only: it is lost when the app quits. It moves into the
/// encrypted local database once that exists (plan phase 4).
class CallHistory extends Notifier<List<CallRecord>> {
  static const maxEntries = 500;

  @override
  List<CallRecord> build() => const [];

  void add(CallRecord record) {
    // One entry per call, even if a late signal reports it again.
    if (state.any((r) => r.callId == record.callId)) return;
    final next = [record, ...state];
    state = next.length > maxEntries ? next.sublist(0, maxEntries) : next;
  }

  void clear() => state = const [];
}

final callHistoryProvider = NotifierProvider<CallHistory, List<CallRecord>>(
  CallHistory.new,
);
