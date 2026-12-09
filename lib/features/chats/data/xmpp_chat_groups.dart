part of 'xmpp_chat_repository.dart';

/// What [XmppChatRepository] knows about one group chat (an XEP-0045 room).
class _Group {
  _Group(this.room);

  /// The room's bare JID, also the chat id.
  final String room;

  /// The group's name: the room subject (every member sees it live), else
  /// the bookmark's name.
  String? name;

  /// Our nick in the room.
  String? nick;

  /// We are in the room now.
  bool joined = false;

  /// A join is on its way.
  bool joining = false;

  /// We were removed, or the room was destroyed: read-only.
  bool removed = false;

  GroupRole? myRole;

  /// Members by bare JID (the affiliation list, kept up to date by
  /// occupant and affiliation events). Never holds ourselves.
  final Map<String, GroupRole> members = {};

  /// Occupants now in the room: nick → real bare JID.
  final Map<String, String> nicks = {};

  /// Members who announced they are leaving: no longer encrypted to or
  /// listed, until they join the room again or we add them again.
  final Set<String> left = {};

  /// Leave announcements from someone still in the room, waiting for them
  /// to go, by bare JID.
  final Map<String, _PendingLeave> pendingLeaves = {};

  /// A display name for [jid]: their nick in the room, if known.
  String? nickOf(String jid) {
    for (final e in nicks.entries) {
      if (e.value == jid) return e.key;
    }
    return null;
  }
}

/// A leave announcement waiting for its sender to leave the room.
class _PendingLeave {
  _PendingLeave(this.id, this.sentAt, this.nick, this.timer);

  final String id;
  final DateTime sentAt;
  final String? nick;
  final Timer timer;
}

/// Group chats in [XmppChatRepository] (phase 3f).
///
/// A group is a members-only, non-anonymous, archived XEP-0045 room on the
/// server's MUC service; its chat id is the room's bare JID. We join with
/// our JID's local part as nick and no history (the controller fetches it
/// from the room's archive). An XEP-0402 bookmark with autojoin keeps the
/// group on every device: each device joins the bookmarked rooms after
/// signing in, and leaving removes the bookmark everywhere.
///
/// Invitations from roster contacts are accepted on their own; others wait
/// in [watchGroupInvites] for the user.
///
/// Encrypted mode: one groupchat stanza carries one envelope for every
/// device of every member (real JIDs from the member list) plus our other
/// devices, addressed to the room (docs/E2EE_ENVELOPE.md, section 8). No
/// receipts or read markers in groups; typing, edits, deletions, reactions
/// and replies work as in direct chats (only the sender may edit or
/// delete). The developer sign-in sends plain groupchat messages.
///
/// Leaving: XEP-0045 does not let a member give up their own membership
/// (ejabberd: "not-allowed"), so the leaver first sends a leave
/// announcement into the room (encrypted: a `group_leave` envelope; plain:
/// `<left xmlns="urn:skylar:group:0"/>`), archived by the room, then
/// leaves. Every member stops encrypting to them and shows "X left the
/// group"; an owner's or admin's device that sees it (live or in the
/// room's archive) sets the leaver's affiliation to none. The leaver is
/// always the sender the room reports (real JID), never a nick or anything
/// in the payload. An owner who leaves stays owner; the last owner first
/// makes another member owner (docs/E2EE_ENVELOPE.md, section 8b).
extension _Groups on XmppChatRepository {
  /// Shown when a group has no name yet.
  static const unnamed = 'Group';

  String get _ownNick => selfJid.split('@').first;

  _Group _group(String room) => _groups.putIfAbsent(room, () => _Group(room));

  int _memberCount(_Group g) =>
      ({...g.members.keys, ...g.nicks.values}
            ..remove(selfJid)
            ..removeAll(g.left))
          .length +
      1;

  /// Creates or updates the chat of [room] (title, member count).
  void _ensureGroupChat(String room) {
    final g = _group(room);
    final title = g.name ?? unnamed;
    final count = _memberCount(g);
    final chat = _chats[room];
    if (chat == null) {
      _chats[room] = Chat(
        id: room,
        kind: ChatKind.group,
        title: title,
        memberCount: count,
        encrypted: encrypted,
      );
    } else if (chat.title != title || chat.memberCount != count) {
      _chats[room] = chat.copyWith(title: title, memberCount: count);
    }
  }

  void _groupChanged(String room) {
    _ensureGroupChat(room);
    _notify();
  }

  /// Who an encrypted group message goes to: every member and everyone in
  /// the room, by real bare JID, without ourselves and those who announced
  /// they are leaving.
  List<String> _recipientsOf(_Group g) =>
      ({...g.members.keys, ...g.nicks.values}
            ..remove(selfJid)
            ..removeAll(g.left))
          .toList()
        ..sort();

  /// Why nothing can be sent to group [chatId] now, or null.
  String? _cannotSend(String chatId) {
    final g = _groups[chatId];
    if (g == null) return null;
    if (g.removed) return 'Not sent: you are no longer in this group.';
    if (!g.joined) return 'Not sent: not connected to this group yet.';
    return null;
  }

  GroupDetails? _details(String chatId) {
    final g = _groups[chatId];
    if (g == null) return null;
    final online = g.nicks.values.toSet();
    String nameOf(String jid) =>
        g.nickOf(jid) ?? XmppChatRepository.displayName(jid);
    final members =
        [
          if (g.myRole != null && !g.removed)
            GroupMember(
              jid: selfJid,
              name: XmppChatRepository.displayName(selfJid),
              role: g.myRole!,
              online: g.joined,
              isSelf: true,
            ),
          for (final e in g.members.entries)
            if (!g.left.contains(e.key))
              GroupMember(
                jid: e.key,
                name: nameOf(e.key),
                role: e.value,
                online: online.contains(e.key),
              ),
        ]..sort((a, b) {
          final byRole = a.role.index.compareTo(b.role.index);
          return byRole != 0 ? byRole : a.name.compareTo(b.name);
        });
    return GroupDetails(
      id: chatId,
      name: g.name ?? unnamed,
      members: members,
      myRole: g.removed ? null : g.myRole,
      joined: g.joined,
      removed: g.removed,
    );
  }

  XmppGroupTransport _transport() {
    final t = groups;
    if (t == null) {
      throw const GroupException('Group chats need a connection.');
    }
    return t;
  }

  // --- joining --------------------------------------------------------------

  /// Joins [room] (our nick, or another one when it is taken). Failures are
  /// logged; [RoomJoinFailed] events follow from the core as well.
  Future<void> _join(String room) async {
    final t = groups;
    if (t == null) return;
    final g = _group(room);
    if (g.joined || g.joining) return;
    g.joining = true;
    _ensureGroupChat(room);
    var nick = g.nick ?? _ownNick;
    try {
      for (var attempt = 0; attempt < 3; attempt++) {
        try {
          final joined = await t.joinRoom(room, nick);
          if (_disposed) return;
          _onJoined(room, joined.nick, joined.affiliation, joined.subject);
          return;
        } catch (e) {
          // The core's error text starts with the condition, e.g.
          // "conflict (cancel)": our nick is taken.
          if (!'$e'.contains('conflict (')) {
            _log('Could not join $room: $e');
            return;
          }
          nick = '$_ownNick-${_newId().substring(0, 4)}';
        }
      }
    } finally {
      g.joining = false;
    }
  }

  void _onJoined(
    String room,
    String nick,
    String affiliation,
    String? subject,
  ) {
    final g = _group(room);
    g.joined = true;
    g.removed = false;
    g.nick = nick;
    g.myRole = GroupRole.fromAffiliation(affiliation) ?? g.myRole;
    if (subject != null && subject.trim().isNotEmpty) g.name = subject.trim();
    _groupChanged(room);
    unawaited(_refreshMembers(room));
  }

  /// Reads the room's member list (owners, admins, members).
  Future<void> _refreshMembers(String room) async {
    final t = groups;
    final g = _groups[room];
    if (t == null || g == null) return;
    try {
      final list = await t.roomMembers(room);
      if (_disposed) return;
      g.members.clear();
      for (final m in list) {
        final role = GroupRole.fromAffiliation(m.affiliation);
        final jid = XmppChatRepository._bare(m.jid);
        if (role == null) continue;
        if (jid == selfJid) {
          g.myRole = role;
        } else {
          g.members[jid] = role;
        }
      }
      _groupChanged(room);
    } catch (e) {
      // Members not allowed to read the list: occupants still count.
      _log('Member list of $room unavailable: $e');
    }
  }

  /// After signing in: joins the groups bookmarked with autojoin (on this
  /// or another device).
  Future<void> _restoreGroups() async {
    final t = groups;
    if (t == null) return;
    try {
      final joined = {for (final r in t.joinedRooms()) r.room};
      for (final b in await t.bookmarks()) {
        if (_disposed) return;
        final room = XmppChatRepository._bare(b.jid);
        final g = _group(room);
        if ((b.name ?? '').trim().isNotEmpty) g.name ??= b.name!.trim();
        _ensureGroupChat(room);
        if (b.autojoin && !joined.contains(room)) unawaited(_join(room));
      }
      _notify();
    } catch (e) {
      _log('Bookmarks unavailable: $e');
    }
  }

  Future<void> _bookmark(String room) async {
    try {
      await _transport().setBookmark(
        Bookmark(
          jid: room,
          name: _groups[room]?.name,
          nick: _groups[room]?.nick ?? _ownNick,
          autojoin: true,
        ),
      );
    } catch (e) {
      _log('Bookmark of $room not saved: $e');
    }
  }

  // --- management -----------------------------------------------------------

  Future<String> _createGroup(String name, List<String> members) async {
    final title = name.trim();
    if (title.isEmpty) throw const GroupException('Enter a group name.');
    final t = _transport();
    final String? service;
    try {
      service = await t.mucService();
    } catch (e) {
      throw GroupException('Could not reach the server: $e');
    }
    if (service == null) {
      throw const GroupException('This server has no group chats.');
    }
    final room = 'g-${_newId()}@$service';
    final g = _group(room)..name = title;
    try {
      final joined = await t.createRoom(
        room,
        _ownNick,
        RoomConfig(
          name: title,
          persistent: true,
          membersOnly: true,
          nonAnonymous: true,
          archiving: true,
          allowInvites: false,
          public: false,
          changeSubject: false,
        ),
      );
      g.myRole = GroupRole.owner;
      _onJoined(room, joined.nick, 'owner', null);
      await t.setRoomSubject(room, title);
    } catch (e) {
      _groups.remove(room);
      _chats.remove(room);
      _notify();
      if (e is GroupException) rethrow;
      throw GroupException('The group could not be created: $e');
    }
    await _bookmark(room);
    await _addMembers(room, members);
    return room;
  }

  /// Makes [jids] members of [room] and invites them (XEP-0249 direct
  /// invitations; their client joins on its own when we are a contact).
  Future<void> _addMembers(String room, List<String> jids) async {
    final t = _transport();
    final g = _groups[room];
    if (g == null) return;
    final failed = <String>[];
    for (final raw in jids) {
      final jid = XmppChatRepository._bare(raw.trim());
      if (jid.isEmpty || jid == selfJid) continue;
      try {
        await t.setRoomAffiliation(room, jid, 'member');
        g.members[jid] ??= GroupRole.member;
        g.left.remove(jid);
        await t.sendDirectInvite(jid, room, reason: g.name);
      } catch (e) {
        _log('Could not add $jid to $room: $e');
        failed.add(jid);
      }
    }
    _groupChanged(room);
    if (failed.isNotEmpty) {
      throw GroupException(
        'Could not add ${failed.map(XmppChatRepository.displayName).join(', ')}.',
      );
    }
  }

  Future<void> _removeMember(String room, String jid) async {
    final g = _groups[room];
    if (g == null) return;
    try {
      await _transport().setRoomAffiliation(room, jid, 'none');
    } catch (e) {
      throw GroupException(
        'Could not remove ${XmppChatRepository.displayName(jid)}: $e',
      );
    }
    g.members.remove(jid);
    g.nicks.removeWhere((_, v) => v == jid);
    _groupChanged(room);
  }

  Future<void> _rename(String room, String name) async {
    final title = name.trim();
    final g = _groups[room];
    if (g == null || title.isEmpty || title == g.name) return;
    final t = _transport();
    try {
      await t.setRoomConfig(room, RoomConfig(name: title));
      await t.setRoomSubject(room, title);
    } catch (e) {
      throw GroupException('The group could not be renamed: $e');
    }
    g.name = title;
    _groupChanged(room);
    await _bookmark(room);
  }

  /// Leaves [room]: a leave announcement into the room (so an owner or
  /// admin removes our membership and members stop encrypting to us), the
  /// bookmark removed (so our other devices leave too), out of the room
  /// and the chat removed. A member can't give up their own membership
  /// (XEP-0045), hence the announcement. An owner stays owner; the last
  /// owner first makes another member owner.
  Future<void> _leave(String room) async {
    final t = groups;
    final g = _groups[room];
    if (t != null && g != null) {
      if (g.joined && !g.removed) {
        if (g.myRole == GroupRole.owner) await _handOver(room);
        await _announceLeave(room);
      }
      try {
        await t.removeBookmark(room);
      } catch (e) {
        _log('Bookmark of $room not removed: $e');
      }
      try {
        await t.leaveRoom(room);
      } catch (e) {
        _log('Could not leave $room: $e');
      }
    }
    _dropGroup(room);
  }

  /// Sends the leave announcement and waits (briefly) for the server's ack,
  /// so it is in the room before we leave. Failures are logged: leaving
  /// goes ahead.
  Future<void> _announceLeave(String room) async {
    final acked = <String>{};
    String? want;
    final done = Completer<void>();
    final sub = transport.events.listen((e) {
      if (e.kind != XmppEventKind.acked || e.id == null) return;
      acked.add(e.id!);
      if (e.id == want && !done.isCompleted) done.complete();
    });
    try {
      if (encrypted) {
        final sent = await _seal(
          room,
          GroupLeaveContent(id: _newId(), sentAt: _now().toUtc()),
          E2eeDelivery.message,
        );
        want = sent.stanzaId;
      } else {
        want = _transport().sendPayload(
          to: room,
          xml: '<left xmlns="${XmppChatRepository.groupNamespace}"/>',
          // Archived by the room, so admins who are offline see it later.
          storeHint: StoreHint.store,
        );
      }
      if (acked.contains(want) && !done.isCompleted) done.complete();
      await done.future.timeout(
        const Duration(seconds: 3),
        onTimeout: () =>
            _log('Leave announcement to $room not acknowledged yet'),
      );
    } catch (e) {
      _log('Leave announcement to $room not sent: $e');
    } finally {
      await sub.cancel();
    }
  }

  /// We are an owner about to leave: when no other owner is left, makes
  /// another member owner (an admin first, then by JID), so someone in the
  /// group can still manage it. Alone in the group, the room just stays.
  Future<void> _handOver(String room) async {
    final t = _transport();
    final g = _groups[room];
    try {
      final list = await t.roomMembers(room);
      String bare(RoomMember m) => XmppChatRepository._bare(m.jid);
      if (list.any((m) => m.affiliation == 'owner' && bare(m) != selfJid)) {
        return;
      }
      int rank(RoomMember m) => m.affiliation == 'admin' ? 0 : 1;
      final next =
          list
              .where(
                (m) =>
                    bare(m) != selfJid &&
                    !(g?.left.contains(bare(m)) ?? false) &&
                    (m.affiliation == 'admin' || m.affiliation == 'member'),
              )
              .toList()
            ..sort((a, b) {
              final byRole = rank(a).compareTo(rank(b));
              return byRole != 0 ? byRole : bare(a).compareTo(bare(b));
            });
      if (next.isEmpty) return;
      final heir = bare(next.first);
      await t.setRoomAffiliation(
        room,
        heir,
        'owner',
        reason: 'The last owner left',
      );
      _log('Made $heir owner of $room');
    } catch (e) {
      _log('No new owner for $room: $e');
    }
  }

  /// A leave announcement from [jid] (the sender the room reported) in
  /// [room]. Someone still in the room is waited for: live, they leave
  /// right after announcing; an old announcement from the archive whose
  /// sender came back since is dropped when they don't go.
  void _onMemberLeft(
    String room,
    String jid, {
    required String id,
    required DateTime sentAt,
  }) {
    final g = _groups[room];
    if (g == null || jid == selfJid) return;
    if (g.nicks.containsValue(jid)) {
      g.pendingLeaves.remove(jid)?.timer.cancel();
      g.pendingLeaves[jid] = _PendingLeave(
        id,
        sentAt,
        g.nickOf(jid),
        Timer(leaveGrace, () => g.pendingLeaves.remove(jid)),
      );
      return;
    }
    _memberLeft(g, jid, id: id, sentAt: sentAt);
  }

  void _memberLeft(
    _Group g,
    String jid, {
    required String id,
    required DateTime sentAt,
    String? nick,
  }) {
    final room = g.room;
    g.left.add(jid);
    final lineId = 'left-$id';
    if (!(_messages[room]?.any((m) => m.id == lineId) ?? false)) {
      _ensureGroupChat(room);
      final name = nick ?? XmppChatRepository.displayName(jid);
      _append(
        Message(
          id: lineId,
          chatId: room,
          senderJid: jid,
          senderName: nick,
          text: '$name left the group',
          sentAt: sentAt,
          outgoing: false,
          groupEvent: GroupEvent.memberLeft,
        ),
      );
    }
    _groupChanged(room);
    if (g.joined && !g.removed && (g.myRole?.canManage ?? false)) {
      unawaited(_removeLeaver(room, jid));
    }
  }

  /// We manage [room]: takes away the membership of [jid], who announced
  /// leaving. Only members, and admins when we are an owner (an owner
  /// stays owner); the server's member list decides, not ours.
  Future<void> _removeLeaver(String room, String jid) async {
    final t = groups;
    if (t == null) return;
    try {
      String? affiliation;
      for (final m in await t.roomMembers(room)) {
        if (XmppChatRepository._bare(m.jid) == jid) {
          affiliation = m.affiliation;
        }
      }
      final mine = _groups[room]?.myRole;
      if (affiliation != 'member' &&
          !(affiliation == 'admin' && mine == GroupRole.owner)) {
        return;
      }
      await t.setRoomAffiliation(room, jid, 'none', reason: 'Left the group');
      _log('Removed $jid from $room (left)');
      final g = _groups[room];
      if (g == null) return;
      g.members.remove(jid);
      _groupChanged(room);
    } catch (e) {
      _log('Could not remove $jid from $room after leaving: $e');
    }
  }

  /// A Skylar group payload (developer sign-in): the leave announcement.
  /// The leaver is the sender the room reports, never a nick.
  void _onGroupPayload(XmppEvent e) {
    final room = e.room == null ? null : XmppChatRepository._bare(e.room!);
    final real = e.realJid == null
        ? null
        : XmppChatRepository._bare(e.realJid!);
    if (room == null || real == null || e.outgoing || real == selfJid) return;
    if (!RegExp(r'^<left[\s/>]').hasMatch((e.text ?? '').trimLeft())) return;
    _onMemberLeft(
      room,
      real,
      id: e.originId ?? e.stanzaId ?? e.id ?? _newId(),
      sentAt: _sentAt(e),
    );
  }

  void _dropGroup(String room) {
    for (final p in _groups[room]?.pendingLeaves.values ?? <_PendingLeave>[]) {
      p.timer.cancel();
    }
    _groups.remove(room);
    _chats.remove(room);
    _messages.remove(room);
    _typingTimers.remove(room)?.cancel();
    _notify();
  }

  Future<void> _acceptInvite(String room) async {
    final invite = _invites.remove(room);
    _notify();
    if (invite == null) return;
    await _join(room);
    if (_groups[room]?.joined ?? false) await _bookmark(room);
  }

  Future<void> _declineInvite(String room) async {
    final invite = _invites.remove(room);
    _notify();
    if (invite == null) return;
    try {
      await groups?.declineRoomInvite(room, invite.from);
    } catch (e) {
      _log('Decline to $room not sent: $e');
    }
  }

  // --- events ---------------------------------------------------------------

  void _onRoomEvent(XmppEvent e) {
    final room = e.room == null ? null : XmppChatRepository._bare(e.room!);
    if (room == null || room.isEmpty) {
      if (e.kind == XmppEventKind.bookmarkRemoved) {
        _log('All bookmarks removed');
      }
      return;
    }
    switch (e.kind) {
      case XmppEventKind.roomJoined:
        _onJoined(room, e.nick ?? _ownNick, e.affiliation ?? '', e.text);
      case XmppEventKind.roomJoinFailed:
        final g = _groups[room];
        if (g == null) return;
        if (const {
          'registration-required',
          'forbidden',
          'item-not-found',
        }.contains(e.text)) {
          g
            ..joined = false
            ..removed = true;
          _groupChanged(room);
        }
      case XmppEventKind.roomLeft:
        final g = _groups[room];
        if (g == null) return;
        g.joined = false;
        g.nicks.clear();
        if (const {
          'banned',
          'affiliation',
          'destroyed',
          'members-only',
        }.contains(e.text)) {
          g
            ..removed = true
            ..myRole = null;
          // Removed for good: no use joining again on any device.
          unawaited(
            groups?.removeBookmark(room).catchError((Object _) {}) ??
                Future<void>.value(),
          );
        }
        _groupChanged(room);
      case XmppEventKind.occupant:
        final g = _groups[room];
        final nick = e.nick;
        if (g == null || nick == null) return;
        final real = e.realJid == null
            ? null
            : XmppChatRepository._bare(e.realJid!);
        final self = e.items.contains('110') || real == selfJid;
        final role = GroupRole.fromAffiliation(e.affiliation);
        if (e.available) {
          if (real != null) {
            g.nicks[nick] = real;
            g.left.remove(real); // back in the group
          }
        } else {
          g.nicks.remove(nick);
          // Gone after announcing it: they left.
          final pending = real == null ? null : g.pendingLeaves[real];
          if (pending != null && !g.nicks.containsValue(real)) {
            g.pendingLeaves.remove(real)!.timer.cancel();
            _memberLeft(
              g,
              real!,
              id: pending.id,
              sentAt: pending.sentAt,
              nick: pending.nick,
            );
          }
        }
        if (e.items.contains('303') && e.text != null && real != null) {
          g.nicks[e.text!] = real; // nick change: the new nick follows
        }
        if (self) {
          if (role != null) g.myRole = role;
        } else if (real != null) {
          if (role != null) {
            g.members[real] = role;
          } else if (e.affiliation == 'none' || e.affiliation == 'outcast') {
            g.members.remove(real);
          }
        }
        _groupChanged(room);
      case XmppEventKind.roomAffiliation:
        final g = _groups[room];
        final real = e.realJid == null
            ? null
            : XmppChatRepository._bare(e.realJid!);
        if (g == null || real == null) return;
        final role = GroupRole.fromAffiliation(e.affiliation);
        if (real == selfJid) {
          g.myRole = role;
        } else if (role == null) {
          g.members.remove(real);
        } else {
          // Added again after leaving.
          if (!g.members.containsKey(real)) g.left.remove(real);
          g.members[real] = role;
        }
        _groupChanged(room);
      case XmppEventKind.roomSubject:
        final subject = e.text?.trim() ?? '';
        if (subject.isEmpty) return;
        _group(room).name = subject;
        _groupChanged(room);
      case XmppEventKind.roomInvite:
        final from = e.jid == null ? null : XmppChatRepository._bare(e.jid!);
        if (from == null || _isBlocked(from)) return;
        final g = _groups[room];
        if (g != null && (g.joined || !g.removed)) return;
        if (_isContact(from)) {
          _log('Joining $room (invited by $from)');
          unawaited(() async {
            _invites.remove(room);
            await _join(room);
            if (_groups[room]?.joined ?? false) await _bookmark(room);
          }());
          return;
        }
        _invites[room] = GroupInvite(room: room, from: from, reason: e.reason);
        _notify();
      case XmppEventKind.roomInviteDeclined:
        _log('${e.jid} declined the invitation to $room');
      case XmppEventKind.roomConfigChanged:
        unawaited(_refreshMembers(room));
      case XmppEventKind.bookmark:
        final g = _group(room);
        final name = e.text?.trim() ?? '';
        if (name.isNotEmpty) g.name ??= name;
        _groupChanged(room);
        if (e.autojoin && !g.joined) unawaited(_join(room));
      case XmppEventKind.bookmarkRemoved:
        // Another of our devices left the group: leave here too. Not when
        // we were removed: we drop the bookmark ourselves then, and the
        // server tells this device too; the chat stays, read-only.
        final g = _groups[room];
        if (g == null || g.removed) return;
        unawaited(
          groups?.leaveRoom(room).catchError((Object _) {}) ??
              Future<void>.value(),
        );
        _dropGroup(room);
      default:
        break;
    }
  }

  /// A message, correction, retraction, reaction or typing state sent to a
  /// room (`groupchat`), developer sign-in only: in encrypted mode the
  /// envelopes arrive through [e2ee] and plain text is ignored.
  void _onGroupMessage(XmppEvent e) {
    final room = e.room == null ? null : XmppChatRepository._bare(e.room!);
    if (room == null) return;
    final real = e.realJid == null
        ? null
        : XmppChatRepository._bare(e.realJid!);
    final mine = e.outgoing || real == selfJid;
    // Without a real JID (should not happen in Skylar's non-anonymous
    // rooms) the occupant JID stands in.
    final sender = mine ? selfJid : real ?? '$room/${e.nick ?? ''}';
    if (encrypted) {
      if (!mine && e.kind == XmppEventKind.message) {
        _log('Ignored an unencrypted message in $room');
      }
      return;
    }
    if (!mine && _isBlocked(sender)) return;
    switch (e.kind) {
      case XmppEventKind.message:
        final id = e.originId ?? e.id;
        if (id != null &&
            (_messages[room]?.any((m) => m.id == id && m.outgoing == mine) ??
                false)) {
          return;
        }
        _ensureGroupChat(room);
        if (!mine) _setTyping(room, false);
        _append(
          Message(
            id: id ?? 'in-${_now().microsecondsSinceEpoch}',
            chatId: room,
            senderJid: sender,
            senderName: mine ? null : e.nick,
            text: e.text ?? '',
            sentAt: _sentAt(e),
            outgoing: mine,
            replyTo: e.refId,
          ),
        );
      case XmppEventKind.correction:
        final target = e.refId;
        if (target == null) return;
        _applyCorrection(
          room,
          target,
          e.text ?? '',
          mine: mine,
          sender: sender,
        );
      case XmppEventKind.retraction:
        final target = e.refId;
        if (target == null) return;
        _applyRetraction(room, target, mine: mine, sender: sender);
      case XmppEventKind.reaction:
        final target = e.refId;
        if (target == null) return;
        _applyReaction(
          room,
          target,
          e.items,
          mine: mine,
          sender: sender,
          at: e.timestampMs == null
              ? null
              : DateTime.fromMillisecondsSinceEpoch(e.timestampMs!.toInt()),
        );
      case XmppEventKind.chatState:
        if (mine || !_chats.containsKey(room)) return;
        _setTyping(room, e.text == 'composing');
      default:
        break;
    }
  }
}
