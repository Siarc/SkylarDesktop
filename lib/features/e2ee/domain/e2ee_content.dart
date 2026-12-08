import 'dart:convert';
import 'dart:typed_data';

/// What travels inside an encrypted envelope (docs/E2EE_ENVELOPE.md,
/// "Content"). The Rust core pads and encrypts these bytes; the JSON shape
/// is shared by every Skylar app.
///
/// Every content has an [id] (the message id that receipts, corrections,
/// replies and reactions refer to) and a send time [sentAt]. Unknown types
/// decode as [UnknownContent], so newer apps can add types without breaking
/// older ones.
sealed class E2eeContent {
  const E2eeContent({required this.id, required this.sentAt});

  /// Format version written by this app. A higher version from a peer still
  /// decodes the fields this app knows.
  static const version = 1;

  /// Largest encoded content the core accepts (padded, it fills 256 KiB).
  static const maxBytes = 262140;

  final String id;
  final DateTime sentAt;

  /// The `type` field.
  String get type;

  Map<String, Object?> _fields();

  Uint8List encode() {
    final json = <String, Object?>{
      'v': version,
      'type': type,
      'id': id,
      'ts': sentAt.toUtc().millisecondsSinceEpoch,
      ..._fields(),
    }..removeWhere((_, value) => value == null);
    return Uint8List.fromList(utf8.encode(jsonEncode(json)));
  }

  /// Decodes content bytes. Throws [FormatException] when they are not a
  /// JSON object with a string `id` and `type` and an integer `ts`.
  static E2eeContent decode(List<int> bytes) {
    final json = jsonDecode(utf8.decode(bytes));
    if (json is! Map<String, Object?>) {
      throw const FormatException('content is not a JSON object');
    }
    final id = json['id'];
    final type = json['type'];
    final ts = json['ts'];
    if (id is! String || type is! String || ts is! int) {
      throw const FormatException('content lacks id, type or ts');
    }
    final sentAt = DateTime.fromMillisecondsSinceEpoch(ts, isUtc: true);
    String? str(String key) => json[key] is String ? json[key] as String : null;
    List<String> strings(String key) => switch (json[key]) {
      final List<Object?> list => list.whereType<String>().toList(),
      _ => const [],
    };
    String need(String key) =>
        str(key) ?? (throw FormatException('$type content lacks $key'));

    return switch (type) {
      TextContent.typeName => TextContent(
        id: id,
        sentAt: sentAt,
        body: need('body'),
        replyTo: str('replyTo'),
      ),
      CorrectionContent.typeName => CorrectionContent(
        id: id,
        sentAt: sentAt,
        replaces: need('replaces'),
        body: need('body'),
      ),
      ReactionContent.typeName => ReactionContent(
        id: id,
        sentAt: sentAt,
        to: need('to'),
        reactions: strings('reactions'),
      ),
      ReceiptContent.typeName => ReceiptContent(
        id: id,
        sentAt: sentAt,
        of: strings('of'),
      ),
      DisplayedContent.typeName => DisplayedContent(
        id: id,
        sentAt: sentAt,
        upTo: need('upTo'),
      ),
      TypingContent.typeName => TypingContent(
        id: id,
        sentAt: sentAt,
        state: TypingState.values.asNameMap()[str('state')] ?? TypingState.active,
      ),
      CallSignalContent.typeName => CallSignalContent(
        id: id,
        sentAt: sentAt,
        signal: need('signal'),
      ),
      _ => UnknownContent(id: id, sentAt: sentAt, type: type, json: json),
    };
  }
}

/// A chat message.
final class TextContent extends E2eeContent {
  const TextContent({
    required super.id,
    required super.sentAt,
    required this.body,
    this.replyTo,
  });

  static const typeName = 'text';

  final String body;

  /// Id of the message this one replies to.
  final String? replyTo;

  @override
  String get type => typeName;

  @override
  Map<String, Object?> _fields() => {'body': body, 'replyTo': replyTo};
}

/// Replaces the body of an earlier message by the same sender.
final class CorrectionContent extends E2eeContent {
  const CorrectionContent({
    required super.id,
    required super.sentAt,
    required this.replaces,
    required this.body,
  });

  static const typeName = 'correction';

  final String replaces;
  final String body;

  @override
  String get type => typeName;

  @override
  Map<String, Object?> _fields() => {'replaces': replaces, 'body': body};
}

/// The sender's full set of reactions to a message (empty removes them).
final class ReactionContent extends E2eeContent {
  const ReactionContent({
    required super.id,
    required super.sentAt,
    required this.to,
    required this.reactions,
  });

  static const typeName = 'reaction';

  final String to;
  final List<String> reactions;

  @override
  String get type => typeName;

  @override
  Map<String, Object?> _fields() => {'to': to, 'reactions': reactions};
}

/// Delivery receipt for one or more messages.
final class ReceiptContent extends E2eeContent {
  const ReceiptContent({
    required super.id,
    required super.sentAt,
    required this.of,
  });

  static const typeName = 'receipt';

  final List<String> of;

  @override
  String get type => typeName;

  @override
  Map<String, Object?> _fields() => {'of': of};
}

/// Read marker: everything up to and including [upTo] was displayed.
final class DisplayedContent extends E2eeContent {
  const DisplayedContent({
    required super.id,
    required super.sentAt,
    required this.upTo,
  });

  static const typeName = 'displayed';

  final String upTo;

  @override
  String get type => typeName;

  @override
  Map<String, Object?> _fields() => {'upTo': upTo};
}

enum TypingState { active, composing, paused, inactive, gone }

/// Chat state (typing indicator).
final class TypingContent extends E2eeContent {
  const TypingContent({
    required super.id,
    required super.sentAt,
    required this.state,
  });

  static const typeName = 'typing';

  final TypingState state;

  @override
  String get type => typeName;

  @override
  Map<String, Object?> _fields() => {'state': state.name};
}

/// A call signal (invite, accept, decline, key update...). [signal] is the
/// call feature's own JSON payload, carried unchanged.
final class CallSignalContent extends E2eeContent {
  const CallSignalContent({
    required super.id,
    required super.sentAt,
    required this.signal,
  });

  static const typeName = 'call';

  final String signal;

  @override
  String get type => typeName;

  @override
  Map<String, Object?> _fields() => {'signal': signal};
}

/// A type this app doesn't know yet; [json] holds every field.
final class UnknownContent extends E2eeContent {
  const UnknownContent({
    required super.id,
    required super.sentAt,
    required this._type,
    required this.json,
  });

  final String _type;
  final Map<String, Object?> json;

  @override
  String get type => _type;

  @override
  Map<String, Object?> _fields() => {
    for (final e in json.entries)
      if (!const {'v', 'type', 'id', 'ts'}.contains(e.key)) e.key: e.value,
  };
}
