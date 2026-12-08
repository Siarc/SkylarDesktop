import 'dart:async';
import 'dart:math';

import '../../e2ee/application/e2ee_messenger.dart';
import '../../e2ee/domain/e2ee_content.dart';
import '../../xmpp/xmpp_client.dart';
import '../../xmpp/xmpp_controller.dart';

/// One incoming call signal: the sender's bare JID and the signal's JSON
/// (see `CallSignal`).
typedef IncomingCallSignal = ({String from, String payload});

/// How call signals (invite, accept, decline, cancel, hang-up) travel.
abstract interface class CallSignalChannel {
  /// Signals from other accounts, replayed from the start of the session.
  Stream<IncomingCallSignal> get signals;

  /// Sends [payload] to [to] (a bare JID). Throws when it can't be sent.
  Future<void> send({required String to, required String payload});
}

/// Plain-text signals in `<call xmlns="urn:skylar:call:0">`: only for the
/// developer password sign-in (debug builds).
class PlainCallSignalChannel implements CallSignalChannel {
  const PlainCallSignalChannel(this.transport);

  final XmppCallTransport transport;

  @override
  Stream<IncomingCallSignal> get signals => transport.events
      .where((e) => e.kind == XmppEventKind.callSignal)
      .where((e) => e.jid != null && e.text != null)
      .map((e) => (from: e.jid!.split('/').first, payload: e.text!));

  @override
  Future<void> send({required String to, required String payload}) async =>
      transport.sendCallSignal(to: to, payload: payload);
}

/// Signals inside the Skylar encrypted envelope as `call` content
/// (phone sign-in). Signals from this account's other devices are not
/// delivered (they are copies of what that device sent).
class EncryptedCallSignalChannel implements CallSignalChannel {
  EncryptedCallSignalChannel(this.messenger);

  final E2eeMessenger messenger;
  final _random = Random.secure();

  @override
  Stream<IncomingCallSignal> get signals => messenger.incoming
      .where(
        (e) =>
            e is E2eeReceived &&
            !e.message.outgoing &&
            e.message.content is CallSignalContent,
      )
      .map((e) {
        final message = (e as E2eeReceived).message;
        return (
          from: message.sender.user,
          payload: (message.content as CallSignalContent).signal,
        );
      });

  @override
  Future<void> send({required String to, required String payload}) async {
    final id = List.generate(
      16,
      (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    await messenger.send(
      to,
      CallSignalContent(
        id: id,
        sentAt: DateTime.now().toUtc(),
        signal: payload,
      ),
      delivery: E2eeDelivery.call,
    );
  }
}
