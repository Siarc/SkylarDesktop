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

  /// A display name for [jid]: their nick in the room, if known.
  String? nickOf(String jid) {
    for (final e in nicks.entries) {
      if (e.value == jid) return e.key;
    }
    return null;
  }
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
extension _Groups on XmppChatRepository {
  /// Shown when a group has no name yet.
  static const unnamed = 'Group';

  String get _ownNick => selfJid.split('@').first;

  _Group _group(String room) => _groups.putIfAbsent(room, () => _Group(room));

  int _memberCount(_Group g) =>
      ({...g.members.keys, ...g.nicks.values}..remove(selfJid)).length + 1;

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
  /// the room, by real bare JID, without ourselves.
  List<String> _recipientsOf(_Group g) =>
      ({...g.members.keys, ...g.nicks.values}..remove(selfJid)).toList()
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

  /// Leaves [room]: out of the room, the bookmark removed (so our other
  /// devices leave too), membership given up and the chat removed.
  Future<void> _leave(String room) async {
    final t = groups;
    final g = _groups[room];
    if (t != null && g != null) {
      try {
        await t.removeBookmark(room);
      } catch (e) {
        _log('Bookmark of $room not removed: $e');
      }
      // An owner stays owner (someone must be able to manage the room);
      // others give up their membership, so they get no invitations or
      // messages any more.
      if (g.joined && g.myRole != GroupRole.owner && !g.removed) {
        try {
          await t.setRoomAffiliation(room, selfJid, 'none');
        } catch (e) {
          _log('Membership of $room not given up: $e');
        }
      }
      try {
        await t.leaveRoom(room);
      } catch (e) {
        _log('Could not leave $room: $e');
      }
    }
    _dropGroup(room);
  }

  void _dropGroup(String room) {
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
          if (real != null) g.nicks[nick] = real;
        } else {
          g.nicks.remove(nick);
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
        // Another of our devices left the group: leave here too.
        final g = _groups[room];
        if (g == null) return;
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
