// Encrypted attachments between two phone-signed-in accounts over the real
// dev server: the Skylar server (sign-in, key directory), ejabberd (XMPP and
// its HTTP upload service) and the Rust core. A sends a small image and a
// ~3 MB file to B; B gets both, the image downloads on its own, the file on
// request, and both decrypt to the original bytes. The object stored on the
// upload service is ciphertext.
//
//   flutter test integration_test/attachments_test.dart -d macos \
//     --dart-define-from-file=config/dev.json
//
// Needs SKYLAR_SERVER_URL, SKYLAR_SERVER_READ_TOKEN, SKYLAR_DEV_OTP_CODE and
// SKYLAR_XMPP_HOST; skips itself without them. Each run creates two
// accounts (+88019 and 8 random digits) and removes their devices at the
// end.
//
// Dev server workaround: when the upload service hands out URLs on another
// host than SKYLAR_XMPP_HOST (ejabberd's mod_http_upload put_url/get_url
// not set to the address clients reach), this test's HTTP client sends
// those requests to SKYLAR_XMPP_HOST with the original Host header, and
// prints a warning. The app itself never rewrites URLs.
import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:integration_test/integration_test.dart';
import 'package:skylar_desktop/core/config/dev_config.dart';
import 'package:skylar_desktop/features/account/application/account_controller.dart';
import 'package:skylar_desktop/features/account/data/session_store.dart';
import 'package:skylar_desktop/features/attachments/application/attachment_service.dart';
import 'package:skylar_desktop/features/attachments/application/xmpp_upload_slots.dart';
import 'package:skylar_desktop/features/attachments/data/attachment_cipher.dart';
import 'package:skylar_desktop/features/attachments/data/attachment_http.dart';
import 'package:skylar_desktop/features/attachments/domain/attachment.dart';
import 'package:skylar_desktop/features/chats/application/chat_providers.dart';
import 'package:skylar_desktop/features/chats/data/xmpp_chat_repository.dart';
import 'package:skylar_desktop/features/chats/domain/models.dart';
import 'package:skylar_desktop/features/e2ee/data/e2ee_store.dart';
import 'package:skylar_desktop/features/e2ee/data/envelope_xml.dart';
import 'package:skylar_desktop/features/xmpp/outbox_store.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_client.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_controller.dart';
import 'package:skylar_desktop/src/rust/frb_generated.dart';

String _randomTestNumber() {
  final r = Random.secure();
  return '+88019${List.generate(8, (_) => r.nextInt(10)).join()}';
}

/// Sends requests for other hosts to [host], keeping the original Host
/// header (see the header comment: dev server only).
class _HostMappingClient extends http.BaseClient {
  _HostMappingClient(this.host, this.rewrites);

  final String host;
  final List<String> rewrites;
  final _inner = http.Client();

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final url = request.url;
    if (url.host == host) return _inner.send(request);
    rewrites.add(url.host);
    final mapped = http.AbortableStreamedRequest(
      request.method,
      url.replace(host: host),
      abortTrigger: request is http.Abortable ? request.abortTrigger : null,
    );
    mapped.headers.addAll(request.headers);
    mapped.headers['host'] = '${url.host}:${url.port}';
    mapped.contentLength = request.contentLength;
    unawaited(request.finalize().pipe(mapped.sink).catchError((Object _) {}));
    return _inner.send(mapped);
  }

  @override
  void close() => _inner.close();
}

class _Account {
  _Account(List<String> rewrites)
    : container = ProviderContainer(
        overrides: [
          sessionStoreProvider.overrideWithValue(MemorySessionStore()),
          e2eeStoreProvider.overrideWithValue(MemoryE2eeStore()),
          outboxStoreProvider.overrideWithValue(MemoryOutboxStore()),
          attachmentServiceProvider.overrideWith((ref) {
            final service = AttachmentService(
              slots: XmppUploadSlots(ref.read(xmppControllerProvider.notifier)),
              http: AttachmentHttp(
                _HostMappingClient(DevConfig.xmppHost!, rewrites),
              ),
            );
            ref.onDispose(service.http.close);
            return service;
          }),
        ],
      ) {
    container.listen(accountControllerProvider, (_, _) {});
    container.listen(xmppControllerProvider, (_, _) {});
  }

  final ProviderContainer container;
  final events = <XmppEvent>[];
  StreamSubscription<XmppEvent>? _tap;

  AccountController get controller =>
      container.read(accountControllerProvider.notifier);
  String get jid =>
      (container.read(accountControllerProvider) as AccountSignedIn).jid;

  XmppChatRepository get chats =>
      container.read(chatRepositoryProvider) as XmppChatRepository;

  Future<List<Message>> messages(String chatId) =>
      chats.watchMessages(chatId).first;

  Future<Message?> byName(String chatId, String name) async {
    for (final m in await messages(chatId)) {
      if (m.attachment?.name == name) return m;
    }
    return null;
  }

  Future<void> signIn() async {
    await Future<void>.delayed(const Duration(milliseconds: 100));
    for (var attempt = 0; attempt < 3; attempt++) {
      await controller.requestCode(_randomTestNumber());
      try {
        await controller.verifyCode(DevConfig.devOtpCode!);
        return;
      } on AccountExistsException {
        controller.changeNumber();
      }
    }
    fail('three random numbers were taken');
  }

  Future<void> waitOnline() async {
    final end = DateTime.now().add(const Duration(seconds: 20));
    while (container.read(xmppControllerProvider) is! XmppOnline) {
      final s = container.read(xmppControllerProvider);
      if (s is XmppFailed) fail('XMPP sign-in failed: ${s.message}');
      if (DateTime.now().isAfter(end)) fail('XMPP did not come online');
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    _tap = container
        .read(xmppControllerProvider.notifier)
        .events
        .listen(events.add);
    container.listen(chatRepositoryProvider, (_, _) {});
  }

  List<String> get log => [
    for (final entry in container.read(xmppLogProvider)) entry.text,
  ];

  Future<void> close() async => _tap?.cancel();
}

Future<void> _until(
  FutureOr<bool> Function() check,
  String what, {
  Duration timeout = const Duration(seconds: 60),
}) async {
  final end = DateTime.now().add(timeout);
  while (!await check()) {
    if (DateTime.now().isAfter(end)) fail('timed out waiting for $what');
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

/// A real PNG (a gradient), so the sender reads its size and preview.
Future<Uint8List> _png(int width, int height) async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  canvas.drawRect(
    ui.Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
    ui.Paint()
      ..shader = ui.Gradient.linear(
        ui.Offset.zero,
        ui.Offset(width.toDouble(), height.toDouble()),
        [const Color(0xFF3366FF), const Color(0xFFFF6633)],
      ),
  );
  final image = await recorder.endRecording().toImage(width, height);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  return data!.buffer.asUint8List();
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => RustLib.init());

  final skip =
      !DevConfig.serverConfigured ||
          DevConfig.devOtpCode == null ||
          DevConfig.xmppHost == null
      ? 'needs SKYLAR_SERVER_URL, SKYLAR_SERVER_READ_TOKEN, '
            'SKYLAR_DEV_OTP_CODE and SKYLAR_XMPP_HOST'
      : false;

  test(
    'A sends an image and a 3 MB file to B, encrypted end to end',
    () async {
      final rewrites = <String>[];
      final fetch = _HostMappingClient(DevConfig.xmppHost!, rewrites);
      addTearDown(fetch.close);
      final a = _Account(rewrites);
      final b = _Account(rewrites);
      final temp = await Directory.systemTemp.createTemp('skylar-att-e2e');
      addTearDown(() => temp.delete(recursive: true));
      addTearDown(a.container.dispose);
      addTearDown(b.container.dispose);
      final signedOut = <_Account>{};
      addTearDown(() async {
        for (final account in [a, b]) {
          await account.close();
          if (signedOut.contains(account)) continue;
          if (account.container.read(accountControllerProvider)
              is AccountSignedIn) {
            await account.controller.signOut();
          }
        }
      });

      await a.signIn();
      await b.signIn();
      await a.waitOnline();
      await b.waitOnline();
      final aJid = a.jid, bJid = b.jid;

      final service = await a.container
          .read(xmppControllerProvider.notifier)
          .uploadService();
      expect(service, isNotNull, reason: 'the server offers HTTP upload');
      // ignore: avoid_print
      print('upload service ${service!.jid}, max ${service.maxFileSize}');

      final imageBytes = await _png(320, 200);
      final image = File('${temp.path}/sunset.png')
        ..writeAsBytesSync(imageBytes);
      final r = Random.secure();
      final docBytes = Uint8List.fromList(
        List.generate(3 * 1024 * 1024 + 123, (_) => r.nextInt(256)),
      );
      final doc = File('${temp.path}/report.bin')..writeAsBytesSync(docBytes);

      // --- A sends both ---------------------------------------------------
      await a.chats.sendFile(bJid, image.path);
      await a.chats.sendFile(bJid, doc.path);
      for (final name in ['sunset.png', 'report.bin']) {
        final m = (await a.byName(bJid, name))!;
        expect(
          m.status,
          isNot(MessageStatus.failed),
          reason:
              '$name: ${m.attachment?.failure} ${a.log.where((l) => l.contains('ttachment')).join('; ')}',
        );
        expect(m.attachment!.content, isNotNull);
      }
      if (rewrites.isNotEmpty) {
        // ignore: avoid_print
        print(
          'WARNING: the upload service hands out URLs on '
          '${rewrites.toSet().join(', ')}, not ${DevConfig.xmppHost}; '
          'mapped for this test. Set mod_http_upload put_url to '
          'http://${DevConfig.xmppHost}:5280/upload on the dev ejabberd.',
        );
      }

      final sentImage = (await a.byName(bJid, 'sunset.png'))!.attachment!;
      expect([sentImage.width, sentImage.height], [320, 200]);
      expect(sentImage.thumbnail, isNotNull);

      // The stored objects are ciphertext, not the files.
      for (final (name, plain) in [
        ('sunset.png', imageBytes),
        ('report.bin', docBytes),
      ]) {
        final url = (await a.byName(bJid, name))!.attachment!.content!.url;
        expect(url, isNot(contains(name)), reason: 'random slot names');
        final stored = (await fetch.get(Uri.parse(url))).bodyBytes;
        expect(stored.length, encryptedAttachmentSize(plain.length));
        expect(stored.sublist(24, 24 + 64), isNot(plain.sublist(0, 64)));
        var same = 0;
        for (var i = 0; i < plain.length; i += 997) {
          if (stored[24 + i] == plain[i]) same++;
        }
        // Ciphertext: about 1 in 256 sampled bytes match by chance.
        expect(same, lessThan(3 + plain.length ~/ 997 ~/ 50), reason: name);
      }

      // --- B receives -----------------------------------------------------
      await _until(
        () async =>
            (await b.byName(aJid, 'sunset.png'))?.attachment?.state ==
            AttachmentState.ready,
        'the image to arrive and download on its own',
      );
      final gotImage = (await b.byName(aJid, 'sunset.png'))!.attachment!;
      expect(File(gotImage.localPath!).readAsBytesSync(), imageBytes);
      expect([gotImage.width, gotImage.height], [320, 200]);
      expect(gotImage.thumbnail, isNotNull);

      await _until(
        () async => (await b.byName(aJid, 'report.bin')) != null,
        'the file to arrive',
      );
      final docMessage = (await b.byName(aJid, 'report.bin'))!;
      expect(docMessage.attachment!.state, AttachmentState.remote);
      expect(docMessage.attachment!.size, docBytes.length);
      await b.chats.downloadAttachment(aJid, docMessage.id);
      final gotDoc = (await b.byName(aJid, 'report.bin'))!.attachment!;
      expect(gotDoc.state, AttachmentState.ready, reason: '${gotDoc.failure}');
      expect(File(gotDoc.localPath!).readAsBytesSync(), docBytes);

      // On the wire: envelopes only, never the names.
      for (final e in b.events.where((e) => e.kind == XmppEventKind.payload)) {
        expect(e.namespace, EnvelopeXml.namespace);
        expect(e.text, isNot(contains('sunset')));
        expect(e.text, isNot(contains('report.bin')));
      }

      // Receipts reach A.
      await _until(
        () async =>
            (await a.byName(bJid, 'report.bin'))!.status.index >=
            MessageStatus.delivered.index,
        'the delivery receipt',
      );

      // Clean up the decrypted copies.
      for (final path in [gotImage.localPath!, gotDoc.localPath!]) {
        await File(path).parent.delete(recursive: true);
      }

      for (final account in [a, b]) {
        await account.close();
        await account.controller.signOut();
        signedOut.add(account);
        expect(
          account.container.read(accountControllerProvider),
          isA<AccountSignedOut>(),
        );
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 4)),
  );
}
