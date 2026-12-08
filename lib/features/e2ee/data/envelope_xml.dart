import 'dart:convert';
import 'dart:typed_data';

/// The XMPP element that carries an envelope (docs/E2EE_ENVELOPE.md,
/// "On XMPP"): `<skylar-enc xmlns="urn:skylar:e2ee:0">BASE64</skylar-enc>`,
/// standard base64 with padding, no line breaks.
abstract final class EnvelopeXml {
  static const namespace = 'urn:skylar:e2ee:0';
  static const element = 'skylar-enc';

  /// Plain-text body for clients that can't decrypt (and so that servers
  /// store and forward the message like any chat message).
  static const fallbackBody = 'This message is end-to-end encrypted.';

  /// The element for [envelope].
  static String toXml(Uint8List envelope) =>
      '<$element xmlns="$namespace">${base64Encode(envelope)}</$element>';

  /// The envelope bytes from the element's text, or `null` when it is not
  /// valid base64.
  static Uint8List? fromText(String text) {
    try {
      return base64Decode(text.trim());
    } on FormatException {
      return null;
    }
  }
}
