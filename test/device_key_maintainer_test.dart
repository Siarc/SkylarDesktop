import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:skylar_desktop/core/server/key_directory.dart';
import 'package:skylar_desktop/features/e2ee/application/device_key_maintainer.dart';
import 'package:skylar_desktop/features/e2ee/application/e2ee_service.dart';
import 'package:skylar_desktop/features/e2ee/data/device_keys.dart';
import 'package:skylar_desktop/features/e2ee/data/e2ee_store.dart';
import 'package:skylar_desktop/features/e2ee/data/key_directory_peer_key_source.dart';

import 'support/account_fakes.dart';

void main() {
  late FakeKeyDirectory directory;
  late FakeDeviceKeys keys;
  late MemoryE2eeStore store;
  late E2eeService service;
  late DeviceKeyMaintainer maintainer;
  late List<String> log;

  setUp(() {
    directory = FakeKeyDirectory();
    keys = FakeDeviceKeys();
    store = MemoryE2eeStore();
    log = [];
    service = E2eeService(
      ownUser: testJid,
      ownDevice: testDeviceId,
      keys: KeyDirectoryPeerKeySource(directory),
      store: store,
    );
    maintainer = DeviceKeyMaintainer(
      service: service,
      directory: directory,
      keys: keys,
      log: log.add,
    );
    addTearDown(() async {
      maintainer.dispose();
      service.dispose();
    });
  });

  Future<Uint8List?> stored() async =>
      (await store.load(testJid, testDeviceId))?.deviceKeys;

  test('sets up a new device through the service', () async {
    await maintainer.setUpNewDevice();
    expect(directory.calls, [
      'delete $testJid/$testDeviceId',
      'bundle $testJid/$testDeviceId',
      'batch $testJid/$testDeviceId x25519 100',
      'batch $testJid/$testDeviceId ml-kem-768 100',
    ]);
    expect(keys.creates, 1);
    expect(await stored(), keys.made.last);
    // Replaced blobs are wiped.
    expect(keys.made[0], everyElement(0));
    expect(keys.made[1], everyElement(0));
  });

  test('refills only the pools below 20', () async {
    await maintainer.setUpNewDevice();
    directory.calls.clear();
    directory.remaining = const KeyPoolRemaining(x25519: 20, mlKem768: 19);
    expect(await maintainer.refill(), [OneTimeKeyKind.mlKem768]);
    expect(directory.calls, ['batch $testJid/$testDeviceId ml-kem-768 100']);
    expect(await stored(), keys.made.last);

    directory.calls.clear();
    directory.remaining = const KeyPoolRemaining(x25519: 0, mlKem768: 0);
    expect(await maintainer.refill(), OneTimeKeyKind.values);
    expect(directory.calls, hasLength(2));
  });

  test('maintain republishes a changed bundle, then refills', () async {
    await maintainer.setUpNewDevice();
    directory.calls.clear();
    keys.bundleChangesOnMaintain = true;
    directory.remaining = const KeyPoolRemaining(x25519: 5, mlKem768: 50);
    await maintainer.maintain();
    expect(directory.calls, [
      'bundle $testJid/$testDeviceId',
      'batch $testJid/$testDeviceId x25519 100',
    ]);
    expect(directory.bundle, [0xB1]);
    expect(await stored(), keys.made.last);
  });

  test('maintain without changes uploads nothing', () async {
    await maintainer.setUpNewDevice();
    directory.calls.clear();
    await maintainer.maintain();
    expect(directory.calls, isEmpty);
    expect(directory.statusChecks, 1);
  });

  test('refills requested meanwhile fold into one more run', () async {
    await maintainer.setUpNewDevice();
    final hold = directory.holdStatus = Completer<void>();
    final first = maintainer.refillSoon();
    final second = maintainer.refillSoon();
    final third = maintainer.refillSoon();
    await Future<void>.delayed(Duration.zero);
    expect(directory.statusChecks, 1);
    directory.holdStatus = null;
    hold.complete();
    await Future.wait([first, second, third]);
    expect(directory.statusChecks, 2, reason: 'one run, then one more');
  });

  test('a failed background refill is logged, not thrown', () async {
    await maintainer.setUpNewDevice();
    directory.remaining = const KeyPoolRemaining(x25519: 0, mlKem768: 100);
    directory.failUploads = Exception('server down');
    await maintainer.refillSoon();
    expect(log.single, contains('One-time key refill failed'));
  });
}
