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
      RetractionContent.typeName => RetractionContent(
        id: id,
        sentAt: sentAt,
        retracts: need('retracts'),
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
        state:
            TypingState.values.asNameMap()[str('state')] ?? TypingState.active,
      ),
      CallSignalContent.typeName => CallSignalContent(
        id: id,
        sentAt: sentAt,
        signal: need('signal'),
      ),
      FileContent.typeName => FileContent.fromJson(id, sentAt, json),
      GroupLeaveContent.typeName => GroupLeaveContent(id: id, sentAt: sentAt),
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

/// Deletes an earlier message of the same sender for everyone ("delete for
/// everyone"); receivers show it as deleted.
final class RetractionContent extends E2eeContent {
  const RetractionContent({
    required super.id,
    required super.sentAt,
    required this.retracts,
  });

  static const typeName = 'retraction';

  final String retracts;

  @override
  String get type => typeName;

  @override
  Map<String, Object?> _fields() => {'retracts': retracts};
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

/// Group chats only: the sender is leaving the group (docs/E2EE_ENVELOPE.md,
/// section 8b). Sent into the room just before the sender leaves it; an
/// owner's or admin's device that sees it removes the sender's membership,
/// and everyone stops encrypting to them.
final class GroupLeaveContent extends E2eeContent {
  const GroupLeaveContent({required super.id, required super.sentAt});

  static const typeName = 'group_leave';

  @override
  String get type => typeName;

  @override
  Map<String, Object?> _fields() => const {};
}

/// A file (docs/E2EE_ATTACHMENTS.md): the encrypted file is on the
/// server's HTTP upload service at [url]; [key] opens it and [digest] is
/// the SHA-256 of the encrypted file. [name], [mime], [size] and the small
/// image preview travel only here, inside the envelope.
final class FileContent extends E2eeContent {
  FileContent({
    required super.id,
    required super.sentAt,
    required this.url,
    required this.key,
    required this.digest,
    required this.size,
    required this.name,
    this.mime,
    this.thumbnail,
    this.width,
    this.height,
  }) {
    final uri = Uri.tryParse(url);
    if (uri == null ||
        !(uri.isScheme('https') || uri.isScheme('http')) ||
        uri.host.isEmpty) {
      throw const FormatException('file content: url is not http(s)');
    }
    if (key.length != 32 || digest.length != 32) {
      throw const FormatException('file content: key or digest size');
    }
    if (size < 0 || size > maxSize) {
      throw const FormatException('file content: size out of range');
    }
    if ((width ?? 0) < 0 || (height ?? 0) < 0) {
      throw const FormatException('file content: negative dimensions');
    }
  }

  static const typeName = 'file';

  /// Largest file this app accepts (well above any upload limit).
  static const maxSize = 4 * 1024 * 1024 * 1024;

  /// Largest preview kept inside the envelope (keeps the stanza small).
  static const maxThumbnailBytes = 8 * 1024;

  final String url;

  /// The file key (32 bytes, secret).
  final Uint8List key;

  /// SHA-256 of the encrypted file (32 bytes).
  final Uint8List digest;

  /// Plaintext size in bytes.
  final int size;
  final String name;
  final String? mime;

  /// A small PNG preview for images.
  final Uint8List? thumbnail;

  /// Image dimensions in pixels.
  final int? width;
  final int? height;

  bool get isImage => mime?.startsWith('image/') ?? false;

  static FileContent fromJson(
    String id,
    DateTime sentAt,
    Map<String, Object?> json,
  ) {
    String need(String k) => json[k] is String
        ? json[k] as String
        : throw FormatException('file content lacks $k');
    int? integer(String k) => json[k] is int ? json[k] as int : null;
    Uint8List bytes(String k) {
      try {
        return base64.decode(need(k));
      } on FormatException {
        throw FormatException('file content: $k is not base64');
      }
    }

    final thumb = json['thumb'] is String ? bytes('thumb') : null;
    return FileContent(
      id: id,
      sentAt: sentAt,
      url: need('url'),
      key: bytes('key'),
      digest: bytes('digest'),
      size: integer('size') ?? (throw const FormatException('no size')),
      name: need('name'),
      mime: json['mime'] is String ? json['mime'] as String : null,
      thumbnail: thumb != null && thumb.length <= maxThumbnailBytes
          ? thumb
          : null,
      width: integer('width'),
      height: integer('height'),
    );
  }

  @override
  String get type => typeName;

  @override
  Map<String, Object?> _fields() => {
    'url': url,
    'key': base64.encode(key),
    'digest': base64.encode(digest),
    'size': size,
    'name': name,
    'mime': mime,
    'thumb': thumbnail == null ? null : base64.encode(thumbnail!),
    'width': width,
    'height': height,
  };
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
