import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../xmpp/xmpp_controller.dart';
import '../data/linking_service.dart';

sealed class LinkState {
  const LinkState();
}

/// Creating the first offer.
class LinkStarting extends LinkState {
  const LinkStarting();
}

/// Showing a QR code, waiting for the phone.
class LinkShowingCode extends LinkState {
  const LinkShowingCode(this.offer, this.secondsLeft);
  final LinkOffer offer;
  final int secondsLeft;
}

class LinkFailed extends LinkState {
  const LinkFailed(this.error);
  final Object error;
}

class Linked extends LinkState {
  const Linked(this.device);
  final LinkedDevice device;
}

final linkingServiceProvider = Provider<LinkingService>((ref) {
  final service = FakeLinkingService();
  ref.onDispose(service.dispose);
  return service;
});

final linkingControllerProvider =
    NotifierProvider<LinkingController, LinkState>(LinkingController.new);

class LinkingController extends Notifier<LinkState> {
  Timer? _ticker;

  /// Bumped on every new offer, so results from an older offer are ignored.
  int _generation = 0;

  LinkingService get _service => ref.read(linkingServiceProvider);

  @override
  LinkState build() {
    ref.onDispose(() => _ticker?.cancel());
    Future.microtask(_startOffer);
    return const LinkStarting();
  }

  Future<void> retry() => _startOffer();

  Future<void> unlink() async {
    ref.read(xmppControllerProvider.notifier).signOut();
    await _service.unlink();
    await _startOffer();
  }

  /// Dev only: treat this computer as linked after signing in directly with
  /// a dev-server account, since the phone app cannot link devices yet.
  void completeWithDevAccount(LinkedDevice device) {
    _generation++;
    _ticker?.cancel();
    state = Linked(device);
  }

  Future<void> _startOffer() async {
    final generation = ++_generation;
    _ticker?.cancel();
    state = const LinkStarting();

    final LinkOffer offer;
    try {
      offer = await _service.createOffer();
    } catch (e) {
      if (generation == _generation) state = LinkFailed(e);
      return;
    }
    if (generation != _generation) return;

    state = LinkShowingCode(offer, _secondsLeft(offer));
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      final current = state;
      if (current is LinkShowingCode && identical(current.offer, offer)) {
        state = LinkShowingCode(offer, _secondsLeft(offer));
      }
    });

    try {
      final device = await _service.waitForApproval(offer);
      if (generation != _generation) return;
      _ticker?.cancel();
      state = Linked(device);
    } on LinkOfferExpired {
      if (generation == _generation) unawaited(_startOffer());
    } catch (e) {
      if (generation != _generation) return;
      _ticker?.cancel();
      state = LinkFailed(e);
    }
  }

  static int _secondsLeft(LinkOffer offer) {
    final left = offer.expiresAt.difference(DateTime.now()).inSeconds;
    return left < 0 ? 0 : left;
  }
}
