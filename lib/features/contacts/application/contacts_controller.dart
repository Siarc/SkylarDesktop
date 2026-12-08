import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../account/application/account_controller.dart';
import '../../xmpp/xmpp_client.dart';
import '../../xmpp/xmpp_controller.dart';
import '../data/contacts_transport.dart';
import '../domain/contact_models.dart';

export '../domain/contact_models.dart';

/// The phone-signed-in account while its XMPP session is up (or
/// reconnecting), else null. The developer password sign-in has no
/// contacts: it keeps the fixed dev contacts.
final contactsAccountProvider = Provider<String?>((ref) {
  final xmppAccount = ref.watch(
    xmppControllerProvider.select(
      (s) => switch (s) {
        XmppOnline(:final account) => account,
        XmppConnecting(:final account, reconnecting: true) => account,
        _ => null,
      },
    ),
  );
  final phoneJid = ref.watch(
    accountControllerProvider.select(
      (s) => s is AccountSignedIn ? s.jid : null,
    ),
  );
  return xmppAccount != null && xmppAccount == phoneJid ? xmppAccount : null;
});

final contactsTransportProvider = Provider<ContactsTransport>(
  (ref) => XmppContactsTransport(ref.read(xmppControllerProvider.notifier)),
);

/// Which of the given E.164 numbers have a Skylar account (A8).
typedef ContactLookup = Future<List<ContactMatch>> Function(
  List<String> phones,
);

final contactLookupProvider = Provider<ContactLookup>(
  (ref) => ref.read(accountControllerProvider.notifier).lookupContacts,
);

final contactsClockProvider = Provider<DateTime Function()>(
  (ref) => DateTime.now,
);

final contactsControllerProvider =
    NotifierProvider<ContactsController, ContactsState>(ContactsController.new);

/// One contact by bare JID.
final contactViewProvider = Provider.family<ContactView, String>(
  (ref, jid) => ref.watch(contactsControllerProvider).viewOf(jid),
);

/// The outcome of adding a contact by phone number.
sealed class AddContactResult {
  const AddContactResult();
}

/// The number has an account: added to the roster and asked.
class ContactAdded extends AddContactResult {
  const ContactAdded(this.jid);
  final String jid;
}

/// Nobody with this number uses Skylar.
class ContactNotOnSkylar extends AddContactResult {
  const ContactNotOnSkylar();
}

/// The number is our own.
class ContactIsSelf extends AddContactResult {
  const ContactIsSelf();
}

/// The phone-signed-in account's contacts, fed by roster, presence,
/// subscription, avatar and blocklist events of the XMPP session.
///
/// - The roster comes from `rosterLoaded` and roster pushes.
/// - Presence is kept per device; when the last device goes offline the
///   contact's "last seen" is now. For contacts that were already offline,
///   [requestLastSeen] asks the server (XEP-0012).
/// - Profiles (vCard name and avatar) are fetched for every roster contact
///   after the roster loads, again on `avatarChanged`, and (throttled) on
///   presence updates, since a profile change re-sends presence. They are
///   cached in memory only.
/// - A subscription request from someone we asked ourselves is approved
///   at once (that is how a request we sent becomes mutual); any other
///   waits in [ContactsState.requests] for [accept] or [decline].
class ContactsController extends Notifier<ContactsState> {
  /// Presence-triggered profile fetches for one contact are at least this
  /// far apart; the last change in a burst is always fetched.
  static const profileInterval = Duration(seconds: 3);

  /// A known "last seen" is asked again after this long.
  static const lastSeenRefresh = Duration(minutes: 1);

  ContactsTransport? _transport;
  int _generation = 0;
  final Map<String, Timer> _profileTimers = {};
  final Map<String, DateTime> _profileFetchedAt = {};
  final Map<String, DateTime> _lastSeenAskedAt = {};

  DateTime _now() => ref.read(contactsClockProvider)();

  @override
  ContactsState build() {
    final generation = ++_generation;
    final account = ref.watch(contactsAccountProvider);
    ref.onDispose(_reset);
    if (account == null) {
      _transport = null;
      return ContactsState.disabled;
    }
    final transport = ref.read(contactsTransportProvider);
    _transport = transport;
    final sub = transport.events.listen((e) {
      if (generation == _generation && ref.mounted) _onEvent(e);
    });
    ref.onDispose(sub.cancel);
    return ContactsState(enabled: true, self: account);
  }

  void _reset() {
    for (final t in _profileTimers.values) {
      t.cancel();
    }
    _profileTimers.clear();
    _profileFetchedAt.clear();
    _lastSeenAskedAt.clear();
  }

  /// Still the session that started an async call.
  bool _current(int generation) => generation == _generation && ref.mounted;

  ContactsTransport _require() {
    final t = _transport;
    if (t == null || !state.enabled) {
      throw StateError('Contacts need a phone sign-in');
    }
    return t;
  }

  static String _bare(String jid) => jid.split('/').first;

  // --- events -----------------------------------------------------------------

  void _onEvent(XmppEvent e) {
    final jid = e.jid == null ? null : _bare(e.jid!);
    switch (e.kind) {
      case XmppEventKind.online:
        if (!e.resumed) {
          unawaited(_loadBlocklist());
          _scheduleProfile(state.self!, force: true);
        }
      case XmppEventKind.rosterLoaded:
        _loadRoster();
      case XmppEventKind.rosterItem:
        if (jid != null) _onRosterItem(jid, e);
      case XmppEventKind.subscriptionRequest:
        if (jid != null) _onRequest(jid, e.text);
      case XmppEventKind.presence:
        if (jid != null && jid != state.self) _onPresence(jid, e);
      case XmppEventKind.avatarChanged:
        if (jid == null) return;
        if ((e.text ?? '').isEmpty) {
          final old = state.profiles[jid];
          state = state.copyWith(
            profiles: {
              ...state.profiles,
              jid: ContactProfile(name: old?.name),
            },
          );
        } else {
          _scheduleProfile(jid, force: true);
        }
      case XmppEventKind.blocked:
        state = state.copyWith(blocked: {...state.blocked, ...e.items});
      case XmppEventKind.unblocked:
        state = state.copyWith(
          blocked: e.items.isEmpty
              ? const {}
              : state.blocked.difference(e.items.toSet()),
        );
      default:
        break;
    }
  }

  void _loadRoster() {
    final transport = _transport;
    if (transport == null) return;
    final roster = {
      for (final item in transport.roster())
        item.jid: RosterContact(
          jid: item.jid,
          name: item.name,
          subscription: item.subscription,
          pending: item.pending,
        ),
    };
    state = state.copyWith(
      loaded: true,
      roster: roster,
      requests: _withoutAnswered(state.requests, roster),
    );
    for (final jid in roster.keys) {
      if (!state.profiles.containsKey(jid)) _scheduleProfile(jid, force: true);
    }
  }

  void _onRosterItem(String jid, XmppEvent e) {
    final roster = Map.of(state.roster);
    if (e.subscription == 'remove') {
      roster.remove(jid);
    } else {
      final isNew = !roster.containsKey(jid);
      roster[jid] = RosterContact(
        jid: jid,
        name: e.text,
        subscription: e.subscription ?? 'none',
        pending: e.pending,
      );
      if (isNew && !state.profiles.containsKey(jid)) {
        _scheduleProfile(jid, force: true);
      }
    }
    state = state.copyWith(
      roster: roster,
      requests: _withoutAnswered(state.requests, roster),
    );
  }

  /// Requests from contacts that already see us are answered.
  static List<ContactRequest> _withoutAnswered(
    List<ContactRequest> requests,
    Map<String, RosterContact> roster,
  ) => [
    for (final r in requests)
      if (!(roster[r.jid]?.seesUs ?? false)) r,
  ];

  void _onRequest(String jid, String? message) {
    if (jid == state.self) return;
    final contact = state.roster[jid];
    if (contact != null && contact.weAsked && !state.isBlocked(jid)) {
      // We added them: their request is the other half of ours.
      try {
        _transport?.approveSubscription(jid);
      } catch (_) {}
      return;
    }
    if (state.requests.any((r) => r.jid == jid)) return;
    state = state.copyWith(
      requests: [
        ...state.requests,
        ContactRequest(jid: jid, message: message),
      ],
    );
    if (!state.profiles.containsKey(jid)) _scheduleProfile(jid, force: true);
  }

  void _onPresence(String bare, XmppEvent e) {
    final full = e.jid!;
    final resource = full.contains('/')
        ? full.substring(full.indexOf('/') + 1)
        : '';
    final devices = Map<String, DevicePresence>.of(
      state.presence[bare] ?? const {},
    );
    final presence = Map<String, Map<String, DevicePresence>>.of(
      state.presence,
    );
    var lastSeen = state.lastSeen;
    if (e.available) {
      devices[resource] = DevicePresence(
        show: e.show_,
        status: e.text,
        priority: e.priority,
      );
      presence[bare] = devices;
    } else {
      // Unavailable from the bare JID means every device.
      if (resource.isEmpty) {
        devices.clear();
      } else {
        devices.remove(resource);
      }
      if (devices.isEmpty) {
        presence.remove(bare);
        lastSeen = {...lastSeen, bare: _now()};
        _lastSeenAskedAt[bare] = _now();
      } else {
        presence[bare] = devices;
      }
    }
    state = state.copyWith(presence: presence, lastSeen: lastSeen);
    // A profile change re-sends presence; look again (throttled).
    if (e.available && state.roster.containsKey(bare)) _scheduleProfile(bare);
  }

  Future<void> _loadBlocklist() async {
    final generation = _generation;
    try {
      final list = await _require().blocklist();
      if (_current(generation)) state = state.copyWith(blocked: list.toSet());
    } catch (_) {
      // Not supported or not connected: nothing blocked that we know of.
    }
  }

  // --- profiles ---------------------------------------------------------------

  /// Fetches [jid]'s profile soon: at once with [force] (or when never
  /// fetched), else no sooner than [profileInterval] after the last fetch.
  void _scheduleProfile(String jid, {bool force = false}) {
    if (_profileTimers.containsKey(jid)) {
      if (!force) return;
      _profileTimers.remove(jid)!.cancel();
    }
    final last = _profileFetchedAt[jid];
    var delay = Duration.zero;
    if (!force && last != null) {
      final since = _now().difference(last);
      if (since < profileInterval) delay = profileInterval - since;
    }
    _profileTimers[jid] = Timer(delay, () {
      _profileTimers.remove(jid);
      unawaited(_fetchProfile(jid));
    });
  }

  Future<void> _fetchProfile(String jid) async {
    final generation = _generation;
    final transport = _transport;
    if (transport == null) return;
    _profileFetchedAt[jid] = _now();
    try {
      final card = await transport.getVcard(jid == state.self ? null : jid);
      if (!_current(generation)) return;
      _storeProfile(jid, card);
    } catch (_) {
      // No vCard, or not allowed: keep what we have.
    }
  }

  void _storeProfile(String jid, VCard card) {
    String? clean(String? s) => s == null || s.trim().isEmpty ? null : s.trim();
    final photo = card.photo;
    state = state.copyWith(
      profiles: {
        ...state.profiles,
        jid: ContactProfile(
          name: clean(card.fullName) ?? clean(card.nickname),
          avatar: photo == null || photo.isEmpty ? null : photo,
          avatarType: card.photoType,
        ),
      },
    );
  }

  /// Fetches [jid]'s profile if it is not known yet (a chat with someone
  /// outside the roster).
  void requestProfile(String jid) {
    if (!state.enabled || state.profiles.containsKey(jid)) return;
    if (_profileFetchedAt.containsKey(jid)) return;
    _scheduleProfile(jid, force: true);
  }

  /// Our own profile from the server.
  Future<ContactProfile> loadOwnProfile() async {
    final generation = _generation;
    final card = await _require().getVcard();
    final self = state.self!;
    if (_current(generation)) _storeProfile(self, card);
    return state.profiles[self] ?? const ContactProfile();
  }

  /// Sets our name and avatar. A null or empty [avatar] removes the photo.
  Future<void> saveOwnProfile({
    required String name,
    Uint8List? avatar,
    String? avatarType,
  }) async {
    final generation = _generation;
    final card = VCard(
      fullName: name.trim(),
      nickname: name.trim(),
      photoType: avatar == null || avatar.isEmpty ? null : avatarType,
      photo: avatar ?? Uint8List(0),
    );
    await _require().setVcard(card);
    if (_current(generation)) _storeProfile(state.self!, card);
  }

  // --- last seen --------------------------------------------------------------

  /// Asks the server when [jid] was last online, unless they are online or
  /// we asked recently. Only for contacts whose presence we see.
  Future<void> requestLastSeen(String jid) async {
    if (!state.enabled || state.isOnline(jid)) return;
    if (!(state.roster[jid]?.seesThem ?? false)) return;
    final asked = _lastSeenAskedAt[jid];
    if (asked != null && _now().difference(asked) < lastSeenRefresh) return;
    final generation = _generation;
    _lastSeenAskedAt[jid] = _now();
    try {
      final last = await _require().lastActivity(jid);
      if (!_current(generation) || state.isOnline(jid)) return;
      final at = _now().subtract(Duration(seconds: last.seconds.toInt()));
      state = state.copyWith(lastSeen: {...state.lastSeen, jid: at});
    } catch (_) {
      // Hidden or unsupported: no "last seen".
    }
  }

  // --- actions ----------------------------------------------------------------

  /// Looks [phone] (E.164) up on the Skylar server and, when it has an
  /// account, adds it to the roster and asks to see its presence. Throws
  /// the server's errors ([RateLimitedException], …).
  Future<AddContactResult> addByPhone(String phone) async {
    final transport = _require();
    if (ContactsState.phoneOf(state.self!) == phone) {
      return const ContactIsSelf();
    }
    final matches = await ref.read(contactLookupProvider)([phone]);
    if (matches.isEmpty) return const ContactNotOnSkylar();
    final jid = matches.first.jid;
    if (jid == state.self) return const ContactIsSelf();
    await transport.setRosterItem(jid);
    transport.subscribe(jid);
    // If they had asked us first, this answers them too.
    if (state.requests.any((r) => r.jid == jid)) {
      transport.approveSubscription(jid);
      _dropRequest(jid);
    }
    return ContactAdded(jid);
  }

  /// Accepts a contact request: they see our presence, and we ask to see
  /// theirs.
  void accept(String jid) {
    final transport = _require();
    transport.approveSubscription(jid);
    if (!(state.roster[jid]?.weAsked ?? false)) transport.subscribe(jid);
    _dropRequest(jid);
  }

  void decline(String jid) {
    _require().denySubscription(jid);
    _dropRequest(jid);
  }

  void _dropRequest(String jid) {
    state = state.copyWith(
      requests: [
        for (final r in state.requests)
          if (r.jid != jid) r,
      ],
    );
  }

  /// Removes [jid] from the roster, ending both subscriptions.
  Future<void> remove(String jid) => _require().removeRosterItem(jid);

  Future<void> block(String jid) async {
    await _require().block([jid]);
    state = state.copyWith(blocked: {...state.blocked, jid});
    if (state.requests.any((r) => r.jid == jid)) _dropRequest(jid);
  }

  Future<void> unblock(String jid) async {
    await _require().unblock([jid]);
    state = state.copyWith(blocked: state.blocked.difference({jid}));
  }
}
