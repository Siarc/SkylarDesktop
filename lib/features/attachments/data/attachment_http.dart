import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../domain/attachment.dart';

/// Streams encrypted attachments to and from the HTTP upload service
/// (XEP-0363 slots), with progress and cancellation. Files never sit in
/// memory whole.
class AttachmentHttp {
  AttachmentHttp([http.Client? client]) : _client = client ?? http.Client();

  final http.Client _client;

  /// PUTs [file] ([length] bytes) to [url] with the slot's [headers].
  /// Completing [abort] cancels ([AttachmentFailure.cancelled]).
  Future<void> put(
    Uri url,
    Map<String, String> headers,
    File file,
    int length, {
    void Function(int sent)? onProgress,
    Future<void>? abort,
  }) async {
    final request = http.AbortableStreamedRequest(
      'PUT',
      url,
      abortTrigger: abort,
    );
    request.headers.addAll({
      'content-type': 'application/octet-stream',
      ...headers,
    });
    request.contentLength = length;
    var sent = 0;
    // Feed the body while the request is in flight; the socket's
    // backpressure paces the file stream.
    unawaited(
      request.sink
          .addStream(
            file.openRead().map((chunk) {
              sent += chunk.length;
              onProgress?.call(sent);
              return chunk;
            }),
          )
          .then(
            (_) => request.sink.close(),
            onError: (Object _) {
              request.sink.close();
            },
          ),
    );
    try {
      final response = await _client.send(request);
      await response.stream.drain<void>();
      if (response.statusCode != 200 && response.statusCode != 201) {
        throw AttachmentException(
          AttachmentFailure.uploadFailed,
          detail: 'HTTP ${response.statusCode}',
        );
      }
    } on http.RequestAbortedException {
      throw const AttachmentException(AttachmentFailure.cancelled);
    } on AttachmentException {
      rethrow;
    } on Exception catch (e) {
      throw AttachmentException(
        AttachmentFailure.uploadFailed,
        detail: e.runtimeType.toString(),
      );
    }
  }

  /// GETs [url] into [out]. Refuses more than [maxBytes] (the size the
  /// message announced), so a server can't fill the disk.
  Future<int> get(
    Uri url,
    File out, {
    required int maxBytes,
    void Function(int received)? onProgress,
    Future<void>? abort,
  }) async {
    final request = http.AbortableRequest('GET', url, abortTrigger: abort);
    IOSink? sink;
    try {
      final response = await _client.send(request);
      if (response.statusCode != 200) {
        await response.stream.drain<void>();
        throw AttachmentException(
          AttachmentFailure.downloadFailed,
          detail: 'HTTP ${response.statusCode}',
        );
      }
      final announced = response.contentLength;
      if (announced != null && announced > maxBytes) {
        throw const AttachmentException(
          AttachmentFailure.downloadFailed,
          detail: 'larger than announced',
        );
      }
      sink = out.openWrite();
      var received = 0;
      await for (final chunk in response.stream) {
        received += chunk.length;
        if (received > maxBytes) {
          throw const AttachmentException(
            AttachmentFailure.downloadFailed,
            detail: 'larger than announced',
          );
        }
        sink.add(chunk);
        onProgress?.call(received);
      }
      await sink.flush();
      await sink.close();
      sink = null;
      return received;
    } on http.RequestAbortedException {
      throw const AttachmentException(AttachmentFailure.cancelled);
    } on AttachmentException {
      rethrow;
    } on Exception catch (e) {
      throw AttachmentException(
        AttachmentFailure.downloadFailed,
        detail: e.runtimeType.toString(),
      );
    } finally {
      await sink?.close();
    }
  }

  void close() => _client.close();
}
