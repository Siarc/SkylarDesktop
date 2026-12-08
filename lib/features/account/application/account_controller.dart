import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/config/dev_config.dart';
import '../../../core/server/skylar_server_client.dart';
import '../../e2ee/data/device_keys.dart';
import '../../xmpp/xmpp_controller.dart';
import '../data/account_session.dart';
import '../data/device_platform.dart';
import '../data/session_store.dart';

export '../../../core/server/skylar_server_client.dart';
export '../data/account_session.dart';

// --- state -------------------------------------------------------------------

sealed class AccountState {
  const AccountState();
}

/// No Skylar server is configured (see [DevConfig.serverUrl]): phone
/// sign-in is not offered.
class AccountUnavailable extends AccountState {
  const AccountUnavailable();
}

/// Reading the saved session at start-up.
class AccountRestoring extends AccountState {
  const AccountRestoring();
}

/// Not signed in. [error] explains why, when it was not the user's choice
/// (the session ended, or setting up this device failed).
class AccountSignedOut extends AccountState {
  const AccountSignedOut({this.error});
  final Object? error;
}

/// A code was sent to [phone]; waiting for the user to type it.
class AccountCodeSent extends AccountState {
  const AccountCodeSent({
    required this.phone,
    required this.resendAt,
    required this.expiresAt,
  });

  /// E.164.
  final String phone;

  /// When another code may be requested.
  final DateTime resendAt;
  final DateTime expiresAt;
}

/// The code was right; creating and publishing this device's keys.
class AccountSettingUp extends AccountState {
  const AccountSettingUp(this.phone);
  final String phone;
}

/// Signed in. While [reviewingDevices] the app shows the account's other
/// devices before opening the chats.
class AccountSignedIn extends AccountState {
  const AccountSignedIn({
    required this.session,
    this.devices,
    this.reviewingDevices = false,
  });

  final AccountSession session;

  /// The account's devices, most recently active first; null until loaded.
  final List<AccountDevice>? devices;
  final bool reviewingDevices;

  String get jid => session.jid;
  String get phone => session.phone;
  String get deviceId => session.deviceId;

  /// The account's devices other than this one.
  List<AccountDevice> get otherDevices => [
    for (final d in devices ?? const <AccountDevice>[])
      if (d.deviceId != session.deviceId) d,
  ];

  AccountSignedIn copyWith({
    AccountSession? session,
    List<AccountDevice>? devices,
    bool? reviewingDevices,
  }) => AccountSignedIn(
    session: session ?? this.session,
    devices: devices ?? this.devices,
    reviewingDevices: reviewingDevices ?? this.reviewingDevices,
  );
}

/// The session token was refused (revoked, expired, or this device was
/// removed from another device).
class SessionEndedException implements Exception {
  const SessionEndedException();
  @override
  String toString() => 'SessionEndedException';
}

// --- providers ---------------------------------------------------------------

/// The Skylar server, or null when none is configured.
final accountApiProvider = Provider<AccountApi?>((ref) {
  final url = DevConfig.serverUrl;
  final token = DevConfig.serverReadToken;
  if (url == null || token == null) return null;
  final client = SkylarServerClient(baseUrl: Uri.parse(url), readToken: token);
  ref.onDispose(client.close);
  return client;
});

/// Where the session is kept; see [SessionStore] for why release builds
/// keep it in memory only.
final sessionStoreProvider = Provider<SessionStore>(
  (ref) => createSessionStore(),
);

/// This device's encryption keys (the Rust core).
final accountDeviceKeysProvider = Provider<DeviceKeys>(
  (ref) => const RustDeviceKeys(),
);

/// Describes this computer for the server, given its device id.
final thisDeviceProvider = Provider<DeviceInfo Function(String deviceId)>(
  (ref) => describeThisDevice,
);

/// The current time (tests move it).
final accountClockProvider = Provider<DateTime Function()>(
  (ref) => DateTime.now,
);

/// The key directory as this signed-in device, or null when signed out.
/// For fetching peers' bundles (encrypted messaging) and own uploads.
final keyDirectoryProvider = Provider<KeyDirectory?>((ref) {
  final api = ref.watch(accountApiProvider);
  final token = ref.watch(
    accountControllerProvider.select(
      (s) => s is AccountSignedIn ? s.session.sessionToken : null,
    ),
  );
  if (api == null || token == null) return null;
  return api.keyDirectory(token);
});

final accountControllerProvider =
    NotifierProvider<AccountController, AccountState>(AccountController.new);

// --- controller --------------------------------------------------------------

/// Phone-number sign-in and this device's place in the account.
///
/// Temporary product decision: until the phone app can link a computer by
/// QR code, desktop users sign in with their phone number and an SMS code
/// (KEYDIR_API_V2.md, A5), and any signed-in device may remove any other
/// (A6). When QR linking arrives, sign-in and device management move to the
/// phone.
///
/// Signing in: verify the code, create this device's keys (the private
/// keys never leave the device), publish the bundle and one batch of
/// one-time keys of each kind, save the session, connect to XMPP with this
/// device's own token and resource, then show the account's other devices.
class AccountController extends Notifier<AccountState> {
  /// One-time keys uploaded per kind at sign-in.
  static const oneTimeKeyBatchSize = 100;

  /// The XMPP token is refreshed when it has less than this left.
  static const xmppRefreshMargin = Duration(days: 1);

  AccountApi? get _api => ref.read(accountApiProvider);
  SessionStore get _store => ref.read(sessionStoreProvider);
  DeviceKeys get _keys => ref.read(accountDeviceKeysProvider);
  DateTime _now() => ref.read(accountClockProvider)().toUtc();

  /// Adds a line to the connection log (Settings, developer panel).
  void _note(String text) {
    if (ref.mounted) ref.read(xmppLogProvider.notifier).add(text);
  }

  @override
  AccountState build() {
    if (ref.read(accountApiProvider) == null) return const AccountUnavailable();
    Future.microtask(_restore);
    return const AccountRestoring();
  }

  /// The signed-in session, or null.
  AccountSession? get session => switch (state) {
    AccountSignedIn(:final session) => session,
    _ => null,
  };

  // --- sign-in -------------------------------------------------------------

  /// Sends a sign-in code to [phone] (E.164). Also used to resend.
  Future<void> requestCode(String phone) async {
    final api = _require();
    final sent = await api.requestCode(phone);
    if (!ref.mounted) return;
    final now = _now();
    state = AccountCodeSent(
      phone: phone,
      resendAt: now.add(sent.resendIn),
      expiresAt: now.add(sent.expiresIn),
    );
  }

  /// Back to the phone number.
  void changeNumber() {
    if (state is AccountCodeSent) state = const AccountSignedOut();
  }

  /// Checks [code] and signs this device in. Code errors
  /// ([WrongCodeException], [CodeExpiredException], …) leave the state at
  /// [AccountCodeSent]; if setting up the device fails afterwards the state
  /// becomes [AccountSignedOut] with the error. Either way it throws.
  Future<void> verifyCode(String code) async {
    final api = _require();
    final sent = state;
    if (sent is! AccountCodeSent) throw StateError('No code was requested');

    final deviceId = await _store.deviceId();
    final signIn = await api.verifyCode(
      phone: sent.phone,
      code: code,
      device: ref.read(thisDeviceProvider)(deviceId),
    );
    if (!ref.mounted) return;
    state = AccountSettingUp(signIn.phone);

    final AccountSession session;
    try {
      final deviceKeys = await _publishNewKeys(
        api.keyDirectory(signIn.sessionToken),
        user: signIn.jid,
        deviceId: deviceId,
      );
      session = AccountSession(
        deviceId: deviceId,
        sessionToken: signIn.sessionToken,
        sessionExpiresAt: signIn.expiresAt,
        jid: signIn.jid,
        phone: signIn.phone,
        xmpp: signIn.xmpp,
        deviceKeys: deviceKeys,
      );
      await _store.save(session);
    } catch (e) {
      // Do not leave a half set-up device in the account.
      try {
        await api.removeDevice(signIn.sessionToken, deviceId);
      } catch (_) {}
      if (ref.mounted) state = AccountSignedOut(error: e);
      rethrow;
    }
    if (!ref.mounted) return;

    final others = signIn.devices.where((d) => d.deviceId != deviceId);
    state = AccountSignedIn(
      session: session,
      devices: signIn.devices,
      reviewingDevices: others.isNotEmpty,
    );
    unawaited(_connectXmpp(session));
  }

  /// Leaves the devices review and opens the app.
  void finishDeviceReview() {
    final s = state;
    if (s is AccountSignedIn && s.reviewingDevices) {
      state = s.copyWith(reviewingDevices: false);
    }
  }

  // --- devices -------------------------------------------------------------

  /// Reloads the account's devices.
  Future<List<AccountDevice>> refreshDevices() async {
    final s = _signedIn();
    final devices = await _authed(
      () => _require().devices(s.session.sessionToken),
    );
    final now = state;
    if (now is AccountSignedIn &&
        now.session.sessionToken == s.session.sessionToken) {
      state = now.copyWith(devices: devices);
    }
    return devices;
  }

  /// Signs [deviceId] out and deletes its keys. Removing this device signs
  /// this computer out.
  Future<void> removeDevice(String deviceId) async {
    final s = _signedIn();
    if (deviceId == s.deviceId) return signOut();
    try {
      await _authed(
        () => _require().removeDevice(s.session.sessionToken, deviceId),
      );
    } on ServerRequestException catch (e) {
      // Already gone (removed from another device meanwhile).
      if (e.status != 404) rethrow;
    }
    final now = state;
    if (now is AccountSignedIn) {
      state = now.copyWith(
        devices: [
          for (final d in now.devices ?? const <AccountDevice>[])
            if (d.deviceId != deviceId) d,
        ],
      );
    }
  }

  /// Signs this computer out: removes this device from the account (which
  /// revokes its tokens and deletes its keys on the server), then forgets
  /// the session and wipes the keys here. Signs out locally even when the
  /// server cannot be reached.
  Future<void> signOut() async {
    final s = state;
    if (s is! AccountSignedIn) return;
    try {
      await _require().removeDevice(s.session.sessionToken, s.deviceId);
    } on UnauthorizedException {
      // Already signed out on the server.
    } catch (e) {
      _note('Could not remove this device from the account: $e');
    }
    await _forget(s.session);
    if (ref.mounted) state = const AccountSignedOut();
  }

  // --- calls ---------------------------------------------------------------

  /// A LiveKit token for [room] from the server.
  Future<CallJoinToken> callToken(String room) {
    final s = _signedIn();
    return _authed(() => _require().callToken(s.session.sessionToken, room));
  }

  // --- internals -----------------------------------------------------------

  AccountApi _require() {
    final api = _api;
    if (api == null) throw StateError('No Skylar server configured');
    return api;
  }

  AccountSignedIn _signedIn() {
    final s = state;
    if (s is! AccountSignedIn) throw StateError('Not signed in');
    return s;
  }

  bool _isCurrent(AccountSession session) {
    if (!ref.mounted) return false;
    final s = state;
    return s is AccountSignedIn &&
        s.session.sessionToken == session.sessionToken;
  }

  /// Runs [call]; a refused session token signs this device out.
  Future<T> _authed<T>(Future<T> Function() call) async {
    final before = session;
    try {
      return await call();
    } on UnauthorizedException {
      if (before != null && _isCurrent(before)) await _sessionEnded(before);
      throw const SessionEndedException();
    }
  }

  Future<void> _restore() async {
    AccountSession? saved;
    try {
      saved = await _store.load();
    } catch (e) {
      debugPrint('Could not read the saved session: $e');
    }
    if (!ref.mounted || state is! AccountRestoring) return;
    if (saved == null) {
      state = const AccountSignedOut();
      return;
    }
    if (saved.isExpired(_now())) {
      await _forget(saved);
      state = const AccountSignedOut(error: SessionEndedException());
      return;
    }
    state = AccountSignedIn(session: saved);
    unawaited(_afterRestore(saved));
  }

  Future<void> _afterRestore(AccountSession session) async {
    await _connectXmpp(session, startup: true);
    if (!_isCurrent(session)) return;
    try {
      await _maintainKeys();
    } catch (e) {
      _note('Key maintenance failed: $e');
    }
    if (!_isCurrent(session)) return;
    try {
      await refreshDevices();
    } catch (e) {
      _note('Could not load devices: $e');
    }
  }

  /// Creates this device's keys and publishes the bundle and one batch of
  /// one-time keys of each kind. Returns the DeviceKeys blob.
  Future<Uint8List> _publishNewKeys(
    KeyDirectory directory, {
    required String user,
    required String deviceId,
  }) async {
    // A device id that signed in before may still have entries (its
    // session expired without signing out): fresh keys replace them, and
    // their batch and key ids would clash with the old ones.
    await directory.deleteDevice(user: user, deviceId: deviceId);

    final created = await _keys.create(user: user, deviceId: deviceId);
    var blob = created.deviceKeys;
    try {
      await directory.publishBundle(
        user: user,
        deviceId: deviceId,
        bundle: created.bundle,
        expiresAt: created.bundleExpires,
      );
      for (final kind in OneTimeKeyKind.values) {
        final made = await _keys.newOneTimeKeys(
          blob,
          kind: kind,
          count: oneTimeKeyBatchSize,
        );
        if (!identical(made.deviceKeys, blob)) wipe(blob);
        blob = made.deviceKeys;
        await directory.uploadBatch(
          user: user,
          deviceId: deviceId,
          batch: made.batch,
        );
      }
      return blob;
    } catch (_) {
      wipe(blob);
      rethrow;
    }
  }

  /// Rotates prekeys when due and republishes the bundle if it changed.
  Future<void> _maintainKeys() async {
    final s = _signedIn();
    final old = s.session.deviceKeys;
    final maintained = await _keys.maintain(old, now: _now());
    if (identical(maintained.deviceKeys, old)) return;
    final updated = s.session.copyWith(deviceKeys: maintained.deviceKeys);
    // Store the new blob before uploading anything made from it.
    await _store.save(updated);
    _replaceSession(updated);
    wipe(old);
    if (maintained.bundleChanged) {
      final bundle = await _keys.bundle(updated.deviceKeys);
      await _authed(
        () => _require()
            .keyDirectory(updated.sessionToken)
            .publishBundle(
              user: updated.jid,
              deviceId: updated.deviceId,
              bundle: bundle.bundle,
              expiresAt: bundle.expires,
            ),
      );
    }
  }

  void _replaceSession(AccountSession updated) {
    final s = state;
    if (s is AccountSignedIn &&
        s.session.sessionToken == updated.sessionToken) {
      state = s.copyWith(session: updated);
    }
  }

  /// Signs in to XMPP as this device (X-OAUTH2 with its own token, bound to
  /// resource = device id). Refreshes the token first when it is about to
  /// expire, and once more when a sign-in at start-up fails.
  Future<void> _connectXmpp(
    AccountSession session, {
    bool startup = false,
  }) async {
    if (ref.read(xmppServerProvider) == null) {
      _note('No XMPP server configured; not connecting');
      return;
    }
    var current = session;
    var refreshed = false;
    if (current.xmpp.expiresAt.difference(_now()) < xmppRefreshMargin) {
      final next = await _refreshXmpp(current);
      if (next == null) return;
      current = next;
      refreshed = true;
    }
    while (_isCurrent(current)) {
      try {
        await ref
            .read(xmppControllerProvider.notifier)
            .signIn(
              username: current.xmpp.jid,
              token: current.xmpp.token,
              resource: current.xmpp.resource,
            );
        return;
      } on StateError catch (e) {
        if (!startup || refreshed || !_isCurrent(current)) {
          _note('XMPP sign-in failed: ${e.message}');
          return;
        }
        final next = await _refreshXmpp(current);
        if (next == null) return;
        current = next;
        refreshed = true;
      }
    }
  }

  /// A new XMPP token, saved with the session. Null when it failed (a
  /// refused session signs out).
  Future<AccountSession?> _refreshXmpp(AccountSession session) async {
    try {
      final xmpp = await _authed(
        () => _require().refreshXmppToken(session.sessionToken),
      );
      if (!_isCurrent(session)) return null;
      final updated = (state as AccountSignedIn).session.copyWith(xmpp: xmpp);
      await _store.save(updated);
      _replaceSession(updated);
      _note('XMPP token refreshed');
      return updated;
    } on SessionEndedException {
      return null;
    } catch (e) {
      _note('Could not refresh the XMPP token: $e');
      return null;
    }
  }

  Future<void> _sessionEnded(AccountSession session) async {
    await _forget(session);
    if (ref.mounted) {
      state = const AccountSignedOut(error: SessionEndedException());
    }
  }

  /// Forgets [session] here: disconnects XMPP, clears the store and wipes
  /// the DeviceKeys blob.
  Future<void> _forget(AccountSession session) async {
    if (ref.mounted) ref.read(xmppControllerProvider.notifier).signOut();
    final store = _store;
    try {
      await store.clear();
    } catch (e) {
      debugPrint('Could not clear the saved session: $e');
    }
    wipe(session.deviceKeys);
  }
}
