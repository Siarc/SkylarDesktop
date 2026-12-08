import 'dart:io';
import 'dart:ui' as ui;

import 'package:file_selector/file_selector.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../l10n/generated/app_localizations.dart';
import '../../chats/application/chat_providers.dart';
import '../../chats/domain/models.dart';
import '../domain/attachment.dart';

/// Localized reason for a failed transfer.
String attachmentFailureText(AppLocalizations l10n, Attachment a) =>
    switch (a.failure) {
      AttachmentFailure.tooLarge => l10n.attachmentFailedTooLarge(
        a.maxSize == null ? '?' : formatFileSize(a.maxSize!),
      ),
      AttachmentFailure.noUploadService => l10n.attachmentFailedNoService,
      AttachmentFailure.uploadFailed => l10n.attachmentFailedUpload,
      AttachmentFailure.downloadFailed => l10n.attachmentFailedDownload,
      AttachmentFailure.digestMismatch => l10n.attachmentFailedDigest,
      AttachmentFailure.corrupt => l10n.attachmentFailedCorrupt,
      AttachmentFailure.fileError => l10n.attachmentFailedFile,
      AttachmentFailure.cancelled => l10n.attachmentFailedCancelled,
      AttachmentFailure.notSent || null => l10n.attachmentFailedNotSent,
    };

/// Opens [path] with the system's default app.
Future<bool> openLocalFile(String path) => launchUrl(Uri.file(path));

/// Asks where to save a copy of [path] and copies it there.
Future<bool> saveFileAs(String path, String name) async {
  final location = await getSaveLocation(suggestedName: name);
  if (location == null) return false;
  await File(path).copy(location.path);
  return true;
}

/// The file inside a message bubble: an image preview, or a file row with
/// name, size, progress and actions.
class AttachmentView extends ConsumerWidget {
  const AttachmentView({
    super.key,
    required this.message,
    required this.foreground,
    required this.muted,
  });

  final Message message;
  final Color foreground;
  final Color muted;

  Attachment get _a => message.attachment!;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final repo = ref.read(chatRepositoryProvider);
    void download() => repo.downloadAttachment(message.chatId, message.id);
    void retry() => repo.retryAttachment(message.chatId, message.id);
    void cancel() => repo.cancelAttachment(message.chatId, message.id);

    final a = _a;
    final image =
        a.isImage &&
        (a.thumbnail != null ||
            (a.state == AttachmentState.ready && a.localPath != null));
    return Column(
      key: ValueKey('attachment-${message.id}'),
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (image) _ImagePreview(attachment: a, onTap: () => _open(context)),
        _FileRow(
          attachment: a,
          foreground: foreground,
          muted: muted,
          onDownload: download,
          onRetry: retry,
          onCancel: cancel,
          onOpen: () => _open(context),
          onSave: () => _save(context),
        ),
      ],
    );
  }

  Future<void> _open(BuildContext context) async {
    final path = _a.localPath;
    if (path == null || _a.state != AttachmentState.ready) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    final text = AppLocalizations.of(context).attachmentOpenFailed;
    if (!await openLocalFile(path)) {
      messenger?.showSnackBar(SnackBar(content: Text(text)));
    }
  }

  Future<void> _save(BuildContext context) async {
    final path = _a.localPath;
    if (path == null) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    final l10n = AppLocalizations.of(context);
    try {
      if (await saveFileAs(path, _a.name)) {
        messenger?.showSnackBar(SnackBar(content: Text(l10n.attachmentSaved)));
      }
    } on FileSystemException {
      messenger?.showSnackBar(
        SnackBar(content: Text(l10n.attachmentFailedFile)),
      );
    }
  }
}

class _ImagePreview extends StatelessWidget {
  const _ImagePreview({required this.attachment, required this.onTap});

  final Attachment attachment;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final a = attachment;
    final ready = a.state == AttachmentState.ready && a.localPath != null;
    final aspect = (a.width != null && a.height != null && a.height! > 0)
        ? (a.width! / a.height!).clamp(0.4, 2.5)
        : 4 / 3;
    final Widget picture = ready
        ? Image.file(
            File(a.localPath!),
            key: const ValueKey('attachment-image'),
            fit: BoxFit.cover,
            cacheWidth: 800,
            errorBuilder: (_, _, _) => const Icon(Icons.broken_image_outlined),
          )
        : ImageFiltered(
            imageFilter: ui.ImageFilter.blur(sigmaX: 6, sigmaY: 6),
            child: Image.memory(
              a.thumbnail!,
              key: const ValueKey('attachment-thumbnail'),
              fit: BoxFit.cover,
              gaplessPlayback: true,
            ),
          );
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 320, maxWidth: 360),
          child: AspectRatio(
            aspectRatio: aspect.toDouble(),
            child: MouseRegion(
              cursor: ready ? SystemMouseCursors.click : MouseCursor.defer,
              child: GestureDetector(
                onTap: ready ? onTap : null,
                child: picture,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _FileRow extends StatelessWidget {
  const _FileRow({
    required this.attachment,
    required this.foreground,
    required this.muted,
    required this.onDownload,
    required this.onRetry,
    required this.onCancel,
    required this.onOpen,
    required this.onSave,
  });

  final Attachment attachment;
  final Color foreground;
  final Color muted;
  final VoidCallback onDownload;
  final VoidCallback onRetry;
  final VoidCallback onCancel;
  final VoidCallback onOpen;
  final VoidCallback onSave;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final a = attachment;

    Widget action(
      String tooltip,
      IconData icon,
      VoidCallback onPressed,
      Key key,
    ) => IconButton(
      key: key,
      tooltip: tooltip,
      visualDensity: VisualDensity.compact,
      iconSize: 20,
      color: foreground,
      icon: Icon(icon),
      onPressed: onPressed,
    );

    final actions = <Widget>[
      if (a.busy)
        action(
          l10n.attachmentCancel,
          Icons.close_rounded,
          onCancel,
          const ValueKey('attachment-cancel'),
        )
      else if (a.state == AttachmentState.failed)
        action(
          l10n.attachmentRetry,
          Icons.refresh_rounded,
          onRetry,
          const ValueKey('attachment-retry'),
        )
      else if (a.state == AttachmentState.remote)
        action(
          l10n.attachmentDownload,
          Icons.download_rounded,
          onDownload,
          const ValueKey('attachment-download'),
        )
      else if (a.state == AttachmentState.ready && a.localPath != null) ...[
        action(
          l10n.attachmentOpen,
          Icons.open_in_new_rounded,
          onOpen,
          const ValueKey('attachment-open'),
        ),
        action(
          l10n.attachmentSaveAs,
          Icons.save_alt_rounded,
          onSave,
          const ValueKey('attachment-save'),
        ),
      ],
    ];

    final status = switch (a.state) {
      AttachmentState.failed => attachmentFailureText(l10n, a),
      AttachmentState.uploading || AttachmentState.downloading =>
        '${(a.progress * 100).round()}% · ${formatFileSize(a.size)}',
      _ => formatFileSize(a.size),
    };

    return ConstrainedBox(
      constraints: const BoxConstraints(minWidth: 220),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            a.isImage ? Icons.image_outlined : Icons.insert_drive_file_outlined,
            color: foreground,
            size: 28,
          ),
          const SizedBox(width: 8),
          Flexible(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  a.name,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: foreground,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (a.busy)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: SizedBox(
                      width: 160,
                      child: LinearProgressIndicator(
                        key: const ValueKey('attachment-progress'),
                        value: a.progress > 0 ? a.progress : null,
                        color: foreground,
                        backgroundColor: muted.withValues(alpha: 0.3),
                      ),
                    ),
                  ),
                Text(
                  status,
                  key: const ValueKey('attachment-status'),
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: a.state == AttachmentState.failed
                        ? (foreground == Colors.white
                              ? foreground
                              : theme.colorScheme.error)
                        : muted,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 4),
          ...actions,
        ],
      ),
    );
  }
}
