part of 'xmpp_chat_repository.dart';

/// Attachments in [XmppChatRepository] (docs/E2EE_ATTACHMENTS.md): the
/// file is encrypted and uploaded first, then its [FileContent] goes inside
/// the envelope like a text message. Incoming small images download on
/// their own; other files on request.
extension _Attachments on XmppChatRepository {
  /// Incoming images up to this size download without a tap.
  static const autoDownloadImageBytes = 5 * 1024 * 1024;

  static String _basename(String path) => path
      .split(RegExp(r'[/\\]'))
      .lastWhere((p) => p.isNotEmpty, orElse: () => 'file');

  Future<void> _sendFile(String chatId, String path) async {
    _ensureChat(chatId);
    _typingSent.remove(chatId);
    final name = _basename(path);
    final mime = mimeFromName(name);
    var size = 0;
    try {
      size = await File(path).length();
    } on FileSystemException {
      // Shown as a failed upload below.
    }
    final preview = mime != null && mime.startsWith('image/')
        ? await imagePreview?.call(path)
        : null;
    final message = Message(
      id: _newId(),
      chatId: chatId,
      senderJid: selfJid,
      text: name,
      sentAt: _now(),
      outgoing: true,
      status: MessageStatus.sending,
      attachment: Attachment(
        name: name,
        size: size,
        mime: mime,
        width: preview?.width,
        height: preview?.height,
        thumbnail: preview?.png,
        localPath: path,
        state: AttachmentState.uploading,
      ),
    );
    _append(message);
    await _uploadAndSend(chatId, message.id);
  }

  int _indexOf(String chatId, String id) =>
      _messages[chatId]?.indexWhere((m) => m.id == id) ?? -1;

  Message? _find(String chatId, String id) {
    final i = _indexOf(chatId, id);
    return i < 0 ? null : _messages[chatId]![i];
  }

  void _updateAttachment(
    String chatId,
    String id,
    Attachment Function(Attachment a) change, {
    MessageStatus? status,
    String? error,
    bool clearError = false,
  }) {
    if (_disposed) return;
    final i = _indexOf(chatId, id);
    if (i < 0) return;
    final m = _messages[chatId]![i];
    final a = m.attachment;
    if (a == null) return;
    _replace(
      chatId,
      i,
      m.copyWith(
        attachment: change(a),
        status: status,
        error: error,
        clearError: clearError,
      ),
    );
  }

  /// Progress, at most every whole percent.
  void Function(int done, int total) _progressTo(String chatId, String id) {
    var last = -1;
    return (done, total) {
      final percent = total <= 0 ? 100 : (done * 100 ~/ total).clamp(0, 100);
      if (percent == last) return;
      last = percent;
      _updateAttachment(chatId, id, (a) => a.copyWith(progress: percent / 100));
    };
  }

  void _failAttachment(
    String chatId,
    String id,
    AttachmentFailure failure, {
    int? maxSize,
    String? reason,
  }) {
    final m = _find(chatId, id);
    if (m == null) return;
    _updateAttachment(
      chatId,
      id,
      (a) => a.copyWith(
        state: AttachmentState.failed,
        failure: failure,
        maxSize: maxSize,
      ),
      status: m.outgoing ? MessageStatus.failed : null,
      error: m.outgoing ? reason ?? 'Not sent (${failure.name}).' : null,
    );
  }

  Future<void> _uploadAndSend(String chatId, String id) async {
    final message = _find(chatId, id);
    final attachment = message?.attachment;
    if (message == null ||
        attachment == null ||
        attachment.busy && _transfers.containsKey(id)) {
      return;
    }
    final service = attachments;
    final messenger = e2ee;
    if (service == null || messenger == null) {
      return _failAttachment(
        chatId,
        id,
        AttachmentFailure.notSent,
        reason: 'Files can only be sent in encrypted chats.',
      );
    }
    if (_chats[chatId]?.safetyNumberChanged ?? false) {
      return _failAttachment(
        chatId,
        id,
        AttachmentFailure.notSent,
        reason: 'The safety number changed. Accept it to keep sending.',
      );
    }

    var content = attachment.content;
    if (content == null) {
      final abort = TransferAbort();
      _transfers[id] = abort;
      _updateAttachment(
        chatId,
        id,
        (a) => a.copyWith(
          state: AttachmentState.uploading,
          progress: 0,
          clearFailure: true,
        ),
        status: MessageStatus.sending,
        clearError: true,
      );
      try {
        content = await service.upload(
          id: id,
          sentAt: message.sentAt.toUtc(),
          path: attachment.localPath!,
          name: attachment.name,
          mime: attachment.mime,
          width: attachment.width,
          height: attachment.height,
          thumbnail: attachment.thumbnail,
          onProgress: _progressTo(chatId, id),
          abort: abort,
        );
      } on AttachmentException catch (e) {
        _log('Attachment: upload for $chatId failed: $e');
        return _failAttachment(chatId, id, e.failure, maxSize: e.maxSize);
      } finally {
        _transfers.remove(id);
      }
      final uploaded = content;
      _updateAttachment(
        chatId,
        id,
        (a) => a.copyWith(
          content: uploaded,
          state: AttachmentState.ready,
          progress: 1,
        ),
      );
    } else {
      _updateAttachment(
        chatId,
        id,
        (a) => a.copyWith(state: AttachmentState.ready, clearFailure: true),
        status: MessageStatus.sending,
        clearError: true,
      );
    }

    try {
      final sent = await _seal(chatId, content, E2eeDelivery.message);
      _stanzaToMessage[sent.stanzaId] = id;
      _noteChangedIdentities(chatId, sent.message.safetyNumberChanged);
    } on E2eeException catch (e) {
      _log('E2EE: file to $chatId not sent: ${e.failure.name}');
      if (e.failure == E2eeFailure.safetyNumberChanged && e.device != null) {
        _noteChangedIdentities(chatId, [e.device!]);
      }
      _failAttachment(
        chatId,
        id,
        AttachmentFailure.notSent,
        reason: XmppChatRepository._reason(e),
      );
    } catch (e) {
      _log('E2EE: file to $chatId not sent: $e');
      _failAttachment(
        chatId,
        id,
        AttachmentFailure.notSent,
        reason: 'Not sent: $e',
      );
    }
  }

  void _onFile(DecryptedMessage m, FileContent content) {
    final chatId = m.chatJid;
    if (_messages[chatId]?.any((x) => x.id == content.id) ?? false) return;
    _ensureChat(chatId);
    if (!m.outgoing) _setTyping(chatId, false);
    _append(
      Message(
        id: content.id,
        chatId: chatId,
        senderJid: m.sender.user,
        text: content.name,
        sentAt: content.sentAt.toLocal(),
        outgoing: m.outgoing,
        attachment: Attachment.incoming(content),
        senderName: m.group && !m.outgoing
            ? _groups[chatId]?.nickOf(m.sender.user)
            : null,
      ),
    );
    if (!m.outgoing) {
      _sendControl(
        chatId,
        ReceiptContent(id: _newId(), sentAt: _now().toUtc(), of: [content.id]),
        E2eeDelivery.control,
      );
    }
    if (content.isImage && content.size <= autoDownloadImageBytes) {
      unawaited(_download(chatId, content.id));
    }
  }

  Future<void> _download(String chatId, String id) async {
    final attachment = _find(chatId, id)?.attachment;
    final content = attachment?.content;
    final service = attachments;
    if (attachment == null || content == null || _transfers.containsKey(id)) {
      return;
    }
    if (service == null) return;
    final abort = TransferAbort();
    _transfers[id] = abort;
    _updateAttachment(
      chatId,
      id,
      (a) => a.copyWith(
        state: AttachmentState.downloading,
        progress: 0,
        clearFailure: true,
      ),
    );
    try {
      final path = await service.download(
        content,
        id,
        onProgress: _progressTo(chatId, id),
        abort: abort,
      );
      _updateAttachment(
        chatId,
        id,
        (a) => a.copyWith(
          state: AttachmentState.ready,
          localPath: path,
          progress: 1,
        ),
      );
    } on AttachmentException catch (e) {
      _log('Attachment: download in $chatId failed: $e');
      _failAttachment(chatId, id, e.failure);
    } finally {
      _transfers.remove(id);
    }
  }

  Future<void> _retryAttachment(String chatId, String id) async {
    final m = _find(chatId, id);
    if (m?.attachment == null) return;
    if (m!.outgoing &&
        m.attachment!.localPath != null &&
        m.status == MessageStatus.failed) {
      return _uploadAndSend(chatId, id);
    }
    return _download(chatId, id);
  }
}
