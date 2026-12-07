import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:skylar_desktop/features/linking/application/linking_controller.dart';
import 'package:skylar_desktop/features/linking/data/linking_service.dart';

void main() {
  ProviderContainer makeContainer(FakeLinkingService service) {
    final container = ProviderContainer(
      overrides: [linkingServiceProvider.overrideWithValue(service)],
    );
    addTearDown(container.dispose);
    // Keep the controller alive for the whole test.
    container.listen(linkingControllerProvider, (_, _) {});
    return container;
  }

  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 20));

  test('shows a code, then links after the phone scans it', () async {
    final service = FakeLinkingService(approvalDelay: Duration.zero);
    final container = makeContainer(service);

    expect(container.read(linkingControllerProvider), isA<LinkStarting>());
    await settle();

    final showing = container.read(linkingControllerProvider);
    expect(showing, isA<LinkShowingCode>());
    expect(
      (showing as LinkShowingCode).offer.qrPayload,
      startsWith('skylar-link:'),
    );

    service.simulateScan();
    await settle();
    expect(container.read(linkingControllerProvider), isA<Linked>());
  });

  test('replaces the code when it expires', () async {
    final service = FakeLinkingService(
      offerLifetime: const Duration(milliseconds: 50),
      approvalDelay: Duration.zero,
    );
    final container = makeContainer(service);
    await settle();
    final first =
        (container.read(linkingControllerProvider) as LinkShowingCode).offer;

    await Future<void>.delayed(const Duration(milliseconds: 120));
    final next = container.read(linkingControllerProvider);
    expect(next, isA<LinkShowingCode>());
    expect((next as LinkShowingCode).offer.qrPayload, isNot(first.qrPayload));
  });
}
