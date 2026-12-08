import '../../../core/config/dev_config.dart';
import 'account_session.dart';
import 'device_platform.dart';
import 'session_store_io.dart'
    if (dart.library.js_interop) 'session_store_web.dart'
    as impl;

/// Where this installation keeps its device id and signed-in session.
///
/// There is no secure OS storage yet (blueprint phase 4: Keychain,
/// Credential Manager, Secret Service). Until then:
///
/// * Debug and profile builds ([DevConfig.enabled]) keep everything in a
///   plain JSON file in the app support directory, so developers do not
///   need a new code on every start. The file holds the session token and
///   the XMPP token unencrypted: dev accounts only. (The DeviceKeys blob
///   lives in the E2ee store, `e2ee_state.json`; sessions saved before that
///   still carry it until the next start moves it.)
/// * Release builds keep it in memory only: they must never write private
///   keys or tokens to disk unprotected. Each start of a release build is
///   therefore a new device that signs in again (and gets a new device id).
///
/// TODO(phase 4): move the session (and the E2ee store) to OS key storage
/// and persist in release builds too.
abstract interface class SessionStore {
  /// This installation's device id. Made on first use and kept, also
  /// across sign-out.
  Future<String> deviceId();

  /// The saved session, or null.
  Future<AccountSession?> load();

  Future<void> save(AccountSession session);

  /// Forgets the session (keeps the device id).
  Future<void> clear();
}

/// The store for this build: a file in debug builds, memory in release
/// builds and on web.
SessionStore createSessionStore() =>
    DevConfig.enabled ? impl.createFileSessionStore() : MemorySessionStore();

/// Keeps everything in memory, for release builds and tests.
class MemorySessionStore implements SessionStore {
  MemorySessionStore({this._deviceId, this._session});

  String? _deviceId;
  AccountSession? _session;

  /// What [save] stored last (tests).
  AccountSession? get session => _session;

  @override
  Future<String> deviceId() async => _deviceId ??= newDeviceId();

  @override
  Future<AccountSession?> load() async => _session;

  @override
  Future<void> save(AccountSession session) async => _session = session;

  @override
  Future<void> clear() async => _session = null;
}
