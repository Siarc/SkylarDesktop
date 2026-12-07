import 'dart:async';
import 'dart:convert';
import 'dart:math';

/// A QR offer shown on this computer for the phone to scan.
class LinkOffer {
  const LinkOffer({required this.qrPayload, required this.expiresAt});

  /// What the QR code encodes. The real format (device ephemeral public key,
  /// linking session id, server) comes from the wire spec.
  final String qrPayload;
  final DateTime expiresAt;
}

/// This computer after the phone has signed it into the device list.
class LinkedDevice {
  const LinkedDevice({required this.deviceId, required this.deviceName});

  final String deviceId;
  final String deviceName;
}

class LinkOfferExpired implements Exception {
  const LinkOfferExpired();
}

/// Linking a desktop to the user's phone (blueprint: "Link a computer or
/// browser"). The real implementation talks to the Skylar API and the Rust
/// core; [FakeLinkingService] stands in until those exist.
abstract interface class LinkingService {
  /// Creates a fresh offer for the QR code.
  Future<LinkOffer> createOffer();

  /// Completes once the phone has scanned [offer] and signed this device into
  /// the device list. Throws [LinkOfferExpired] when the offer runs out.
  Future<LinkedDevice> waitForApproval(LinkOffer offer);

  /// Removes this device and wipes its keys.
  Future<void> unlink();

  /// Releases timers and connections.
  void dispose();
}

/// In-memory stand-in. Linking only completes when [simulateScan] is called
/// (wired to a dev-only button on the link screen).
class FakeLinkingService implements LinkingService {
  FakeLinkingService({
    this.offerLifetime = const Duration(seconds: 60),
    this.approvalDelay = const Duration(milliseconds: 800),
    Random? random,
  }) : _random = random ?? Random.secure();

  final Duration offerLifetime;
  final Duration approvalDelay;
  final Random _random;
  Completer<void>? _scan;
  Timer? _expiry;

  @override
  Future<LinkOffer> createOffer() async {
    final bytes = List<int>.generate(32, (_) => _random.nextInt(256));
    return LinkOffer(
      qrPayload: 'skylar-link:v0:${base64Url.encode(bytes)}',
      expiresAt: DateTime.now().add(offerLifetime),
    );
  }

  @override
  Future<LinkedDevice> waitForApproval(LinkOffer offer) async {
    _expiry?.cancel();
    final scan = _scan = Completer<void>();
    _expiry = Timer(offer.expiresAt.difference(DateTime.now()), () {
      if (!scan.isCompleted) scan.completeError(const LinkOfferExpired());
    });
    await scan.future;
    _expiry?.cancel();
    if (approvalDelay > Duration.zero) {
      await Future<void>.delayed(approvalDelay);
    }
    return const LinkedDevice(deviceId: 'dev-desktop-1', deviceName: 'Desktop');
  }

  void simulateScan() {
    final scan = _scan;
    if (scan != null && !scan.isCompleted) scan.complete();
  }

  @override
  Future<void> unlink() async {}

  @override
  void dispose() {
    _expiry?.cancel();
    _expiry = null;
  }
}
