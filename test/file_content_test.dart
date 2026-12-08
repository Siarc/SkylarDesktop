// The `file` envelope content (docs/E2EE_ATTACHMENTS.md) and the
// attachment bubble's failure and retry states.
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:skylar_desktop/features/attachments/domain/attachment.dart';
import 'package:skylar_desktop/features/chats/application/chat_providers.dart';
import 'package:skylar_desktop/features/chats/data/chat_repository.dart';
import 'package:skylar_desktop/features/chats/data/mock_chat_repository.dart';
import 'package:skylar_desktop/features/chats/domain/models.dart';
import 'package:skylar_desktop/features/chats/presentation/conversation_pane.dart';
import 'package:skylar_desktop/features/e2ee/domain/e2ee_content.dart';
import 'package:skylar_desktop/l10n/generated/app_localizations.dart';

FileContent _content({String url = 'https://up.example/a/b.bin'}) =>
    FileContent(
      id: 'f1',
      sentAt: DateTime.utc(2026, 12, 8, 10),
      url: url,
      key: Uint8List(32)..fillRange(0, 32, 1),
      digest: Uint8List(32)..fillRange(0, 32, 2),
      size: 1234,
      name: 'photo.png',
      mime: 'image/png',
      thumbnail: Uint8List.fromList([9, 8, 7]),
      width: 640,
      height: 480,
    );

/// Records the bubble's calls.
class _Repo extends MockChatRepository {
  _Repo() : super(autoReply: false);

  final calls = <String>[];

  @override
  Future<void> retryAttachment(String chatId, String messageId) async =>
      calls.add('retry $messageId');

  @override
  Future<void> downloadAttachment(String chatId, String messageId) async =>
      calls.add('download $messageId');

  @override
  void cancelAttachment(String chatId, String messageId) =>
      calls.add('cancel $messageId');
}

void main() {
  test('file content round trip', () {
    final json =
        jsonDecode(utf8.decode(_content().encode())) as Map<String, Object?>;
    expect(json['type'], 'file');
    expect(json['key'], base64.encode(List.filled(32, 1)));
    expect(json['thumb'], base64.encode([9, 8, 7]));
    final back = E2eeContent.decode(_content().encode()) as FileContent;
    expect(back.url, 'https://up.example/a/b.bin');
    expect(back.key, List.filled(32, 1));
    expect(back.digest, List.filled(32, 2));
    expect(back.size, 1234);
    expect(back.name, 'photo.png');
    expect(back.isImage, isTrue);
    expect(back.thumbnail, [9, 8, 7]);
    expect([back.width, back.height], [640, 480]);
  });

  test('file content refuses bad fields', () {
    Map<String, Object?> base() =>
        jsonDecode(utf8.decode(_content().encode())) as Map<String, Object?>;
    Uint8List bytes(Map<String, Object?> j) =>
        Uint8List.fromList(utf8.encode(jsonEncode(j)));
    for (final change in <void Function(Map<String, Object?>)>[
      (j) => j['url'] = 'file:///etc/passwd',
      (j) => j['url'] = 'javascript:alert(1)',
      (j) => j['key'] = base64.encode(List.filled(31, 0)),
      (j) => j['digest'] = 'not base64!',
      (j) => j.remove('size'),
      (j) => j['size'] = -1,
      (j) => j.remove('name'),
    ]) {
      final j = base();
      change(j);
      expect(() => E2eeContent.decode(bytes(j)), throwsFormatException);
    }
    // An oversized preview is dropped, the file kept.
    final j = base()..['thumb'] = base64.encode(List.filled(9000, 0));
    expect((E2eeContent.decode(bytes(j)) as FileContent).thumbnail, isNull);
  });

  testWidgets('a digest mismatch shows its reason and a retry button', (
    tester,
  ) async {
    final repo = _Repo();
    addTearDown(repo.dispose);
    Message message(AttachmentState state, {AttachmentFailure? failure}) =>
        Message(
          id: 'm1',
          chatId: 'bob@x',
          senderJid: 'bob@x',
          text: 'report.pdf',
          sentAt: DateTime(2026, 12, 8, 10),
          outgoing: false,
          attachment: Attachment(
            name: 'report.pdf',
            size: 3 * 1024 * 1024,
            mime: 'application/pdf',
            content: _content(),
            state: state,
            failure: failure,
            progress: 0.4,
          ),
        );

    Future<void> pump(Message m, {Locale locale = const Locale('en')}) =>
        tester.pumpWidget(
          ProviderScope(
            overrides: [
              chatRepositoryProvider.overrideWithValue(repo as ChatRepository),
            ],
            child: MaterialApp(
              locale: locale,
              localizationsDelegates: const [
                AppLocalizations.delegate,
                ...GlobalMaterialLocalizations.delegates,
              ],
              supportedLocales: AppLocalizations.supportedLocales,
              home: Scaffold(body: MessageBubble(message: m)),
            ),
          ),
        );

    await pump(
      message(
        AttachmentState.failed,
        failure: AttachmentFailure.digestMismatch,
      ),
    );
    expect(find.text('report.pdf'), findsOneWidget);
    expect(
      find.text("The downloaded file doesn't match what was sent"),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('attachment-retry')));
    expect(repo.calls, ['retry m1']);

    await pump(message(AttachmentState.remote));
    expect(find.text('3.0 MB'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('attachment-download')));

    await pump(message(AttachmentState.downloading));
    expect(find.byKey(const ValueKey('attachment-progress')), findsOneWidget);
    expect(find.text('40% · 3.0 MB'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('attachment-cancel')));
    expect(repo.calls, ['retry m1', 'download m1', 'cancel m1']);

    await pump(
      message(AttachmentState.failed, failure: AttachmentFailure.corrupt),
      locale: const Locale('ar'),
    );
    expect(find.text('تعذّر فك تشفير الملف'), findsOneWidget);
  });

  test('sizes and MIME types', () {
    expect(formatFileSize(512), '512 B');
    expect(formatFileSize(1536), '1.5 KB');
    expect(formatFileSize(3 * 1024 * 1024), '3.0 MB');
    expect(mimeFromName('A.JPG'), 'image/jpeg');
    expect(mimeFromName('noext'), isNull);
  });
}
