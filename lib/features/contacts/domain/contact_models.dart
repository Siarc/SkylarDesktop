/// Contacts as the app sees them: the roster, presence per device, profiles
/// (vCard name and avatar), incoming subscription requests and the
/// blocklist. Plain immutable classes, built by the contacts controller
/// from XMPP events.
library;

import 'dart:typed_data';

/// One roster entry (RFC 6121).
class RosterContact {
  const RosterContact({
    required this.jid,
    this.name,
    this.subscription = 'none',
    this.pending = false,
  });

  /// Bare JID.
  final String jid;

  /// The name we gave the contact, if any.
  final String? name;

  /// `none`, `to` (we see them), `from` (they see us) or `both`.
  final String subscription;

  /// Our subscription request is unanswered.
  final bool pending;

  /// We see their presence.
  bool get seesThem => subscription == 'to' || subscription == 'both';

  /// They see our presence.
  bool get seesUs => subscription == 'from' || subscription == 'both';

  /// We asked to see their presence (answered yes or still waiting).
  bool get weAsked => seesThem || pending;
}

/// One online device of a contact.
class DevicePresence {
  const DevicePresence({this.show, this.status, this.priority = 0});

  /// `chat`, `away`, `dnd`, `xa`, or null for plain available.
  final String? show;
  final String? status;
  final int priority;

  bool get away => show == 'away' || show == 'xa';
}

/// A contact's own profile from their vCard.
class ContactProfile {
  const ContactProfile({this.name, this.avatar, this.avatarType});

  /// Full name, else nickname.
  final String? name;
  final Uint8List? avatar;

  /// MIME type of [avatar].
  final String? avatarType;
}

/// Everything the UI shows about one contact.
class ContactView {
  const ContactView({
    required this.jid,
    required this.name,
    this.avatar,
    this.online = false,
    this.away = false,
    this.status,
    this.lastSeen,
    this.roster,
    this.blocked = false,
  });

  final String jid;
  final String name;
  final Uint8List? avatar;

  /// At least one device is online.
  final bool online;

  /// Online, but every device is away.
  final bool away;

  /// Status text of the best online device.
  final String? status;

  /// When the contact was last online (live, or from XEP-0012).
  final DateTime? lastSeen;

  /// Null when not in the roster.
  final RosterContact? roster;
  final bool blocked;

  /// The contact has not accepted our request yet.
  bool get waiting => roster != null && !roster!.seesThem;
}

/// An incoming subscription request.
class ContactRequest {
  const ContactRequest({required this.jid, this.message});

  final String jid;

  /// The request's status text, if any.
  final String? message;
}

class ContactsState {
  const ContactsState({
    this.enabled = false,
    this.self,
    this.loaded = false,
    this.roster = const {},
    this.presence = const {},
    this.lastSeen = const {},
    this.profiles = const {},
    this.requests = const [],
    this.blocked = const {},
  });

  /// Contacts exist only for a phone-signed-in account; the developer
  /// password sign-in keeps the fixed dev contacts.
  static const disabled = ContactsState();

  final bool enabled;

  /// Our own bare JID.
  final String? self;

  /// The roster has been fetched in this session.
  final bool loaded;
  final Map<String, RosterContact> roster;

  /// Bare JID → resource → presence, online devices only.
  final Map<String, Map<String, DevicePresence>> presence;
  final Map<String, DateTime> lastSeen;

  /// Bare JID → profile; ours too, under [self].
  final Map<String, ContactProfile> profiles;
  final List<ContactRequest> requests;
  final Set<String> blocked;

  ContactProfile? get ownProfile => self == null ? null : profiles[self];

  bool isBlocked(String jid) => blocked.contains(jid);

  bool isOnline(String jid) => presence[jid]?.isNotEmpty ?? false;

  /// The contact's phone number when the JID is a phone account
  /// (`<digits>@domain`), else null.
  static String? phoneOf(String jid) {
    final local = jid.split('@').first;
    return RegExp(r'^[1-9]\d{7,14}$').hasMatch(local) ? '+$local' : null;
  }

  /// The roster name, else their profile name, else their phone number,
  /// else the JID's user part.
  String nameOf(String jid) {
    final rosterName = roster[jid]?.name?.trim();
    if (rosterName != null && rosterName.isNotEmpty) return rosterName;
    final profileName = profiles[jid]?.name?.trim();
    if (profileName != null && profileName.isNotEmpty) return profileName;
    return phoneOf(jid) ?? _userPart(jid);
  }

  static String _userPart(String jid) {
    final local = jid.split('@').first;
    return local.isEmpty ? jid : local[0].toUpperCase() + local.substring(1);
  }

  /// We know something about [jid] beyond its address.
  bool knows(String jid) =>
      roster.containsKey(jid) ||
      profiles.containsKey(jid) ||
      presence.containsKey(jid);

  ContactView viewOf(String jid) {
    final devices = presence[jid] ?? const <String, DevicePresence>{};
    DevicePresence? best;
    for (final d in devices.values) {
      if (best == null ||
          (best.away && !d.away) ||
          (best.away == d.away && d.priority > best.priority)) {
        best = d;
      }
    }
    return ContactView(
      jid: jid,
      name: nameOf(jid),
      avatar: profiles[jid]?.avatar,
      online: devices.isNotEmpty,
      away: best?.away ?? false,
      status: best?.status,
      lastSeen: lastSeen[jid],
      roster: roster[jid],
      blocked: blocked.contains(jid),
    );
  }

  /// The roster, by name.
  List<ContactView> get contacts {
    final list = [for (final jid in roster.keys) viewOf(jid)]
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return list;
  }

  ContactsState copyWith({
    bool? loaded,
    Map<String, RosterContact>? roster,
    Map<String, Map<String, DevicePresence>>? presence,
    Map<String, DateTime>? lastSeen,
    Map<String, ContactProfile>? profiles,
    List<ContactRequest>? requests,
    Set<String>? blocked,
  }) => ContactsState(
    enabled: enabled,
    self: self,
    loaded: loaded ?? this.loaded,
    roster: roster ?? this.roster,
    presence: presence ?? this.presence,
    lastSeen: lastSeen ?? this.lastSeen,
    profiles: profiles ?? this.profiles,
    requests: requests ?? this.requests,
    blocked: blocked ?? this.blocked,
  );
}
