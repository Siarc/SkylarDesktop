import 'dart:convert';
import 'dart:math';

/// What a call signal says. Wire names follow Android's hidden call signals
/// (`call_inv`, `call_acc`, ...), see skylar-crypto docs/ENCRYPTION_FLOW.md.
enum CallSignalType {
  /// Ring: the caller is in the room and waits for an answer.
  invite('call_inv'),

  /// The callee answered and is joining the room.
  accept('call_acc'),

  /// The callee declined.
  reject('call_rej'),

  /// The callee is already in another call.
  busy('call_busy'),

  /// The caller gave up before an answer (hung up, or no answer in time).
  cancel('call_cancel'),

  /// Either side hung up an answered call.
  end('call_end');

  const CallSignalType(this.wire);
  final String wire;

  static CallSignalType? fromWire(String? wire) {
    for (final t in values) {
      if (t.wire == wire) return t;
    }
    return null;
  }
}

/// One call signal, as JSON:
/// `{"t":"call_inv","room":"call-…","video":true,"at":<ms>}`. Phone-signed-in
/// accounts send it inside the encrypted envelope as `call` content; the
/// developer sign-in sends it in plain text in
/// `<call xmlns="urn:skylar:call:0">` (see `CallSignalChannel`).
///
/// It carries no key material yet. Android sends its seeds inside
/// `call_inv` / `call_acc`; desktop adds them next (phase 2), and until then
/// uses dev seeds (see `DevCallSeeds`).
class CallSignal {
  const CallSignal({
    required this.type,
    required this.callId,
    this.video = false,
    required this.at,
  });

  final CallSignalType type;

  /// The LiveKit room of this call; also identifies the call.
  final String callId;

  /// An invite for a video call (the callee may still answer with voice).
  final bool video;

  /// When it was sent, by the sender's clock.
  final DateTime at;

  String encode() => jsonEncode({
    't': type.wire,
    'room': callId,
    if (type == CallSignalType.invite) 'video': video,
    'at': at.millisecondsSinceEpoch,
  });

  /// Null for anything that is not a well-formed signal.
  static CallSignal? tryParse(String? payload) {
    if (payload == null) return null;
    try {
      final json = jsonDecode(payload);
      if (json is! Map<String, dynamic>) return null;
      final type = CallSignalType.fromWire(json['t'] as String?);
      final room = json['room'];
      final at = json['at'];
      if (type == null || room is! String || !isValidCallId(room)) return null;
      if (at is! int) return null;
      return CallSignal(
        type: type,
        callId: room,
        video: json['video'] == true,
        at: DateTime.fromMillisecondsSinceEpoch(at),
      );
    } on FormatException {
      return null;
    }
  }

  /// A fresh call id, `call-` + 32 hex (128 random bits), as Android uses.
  static String newCallId([Random? random]) {
    final r = random ?? Random.secure();
    final hex = List.generate(
      16,
      (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    return 'call-$hex';
  }

  static final _callIdPattern = RegExp(r'^call-[0-9a-f]{32}$');

  /// Only ids in our own format are accepted, so a peer cannot steer us into
  /// an arbitrary room.
  static bool isValidCallId(String id) => _callIdPattern.hasMatch(id);
}
