import '../../xmpp/xmpp_client.dart';
import '../../xmpp/xmpp_controller.dart';
import 'attachment_service.dart';

/// Upload slots through the live XMPP connection.
class XmppUploadSlots implements UploadSlots {
  const XmppUploadSlots(this.controller);

  final XmppController controller;

  @override
  Future<UploadService?> uploadService() => controller.uploadService();

  @override
  Future<UploadSlot> requestUploadSlot({
    required String filename,
    required int size,
    String? contentType,
  }) => controller.requestUploadSlot(
    filename: filename,
    size: size,
    contentType: contentType,
  );
}
