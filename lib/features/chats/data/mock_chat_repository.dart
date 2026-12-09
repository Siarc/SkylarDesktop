import 'dart:async';
import 'dart:io';

import '../../attachments/domain/attachment.dart';
import '../domain/models.dart';
import 'chat_repository.dart';

/// In-memory chats for building the UI before XMPP exists.
///
/// Sent messages walk through sending → sent → delivered → read, and direct
/// chats get a canned reply with a typing indicator first, so every UI state
/// can be seen without a server.
class MockChatRepository implements ChatRepository {
  MockChatRepository({
    DateTime Function()? clock,
    this.tickDelay = const Duration(milliseconds: 600),
    this.autoReply = true,
  }) : _now = clock ?? DateTime.now {
    _seed();
  }

  static const String selfJid = 'me@skylar';

  final DateTime Function() _now;
  final Duration tickDelay;
  final bool autoReply;

  final Map<String, Chat> _chats = {};
  final Map<String, List<Message>> _messages = {};
  final Map<String, GroupDetails> _groups = {};
  final _changes = StreamController<void>.broadcast();
  final List<Timer> _timers = [];
  int _nextId = 0;
  bool _disposed = false;

  @override
  Stream<List<Chat>> watchChats() => _watch(_sortedChats);

  @override
  Stream<List<Message>> watchMessages(String chatId) =>
      _watch(() => List.unmodifiable(_messages[chatId] ?? const <Message>[]));

  /// Sample data: the file stays where it is and shows as sent.
  @override
  Future<void> sendFile(String chatId, String path) async {
    if (!_chats.containsKey(chatId)) return;
    final name = path.split(RegExp(r'[/\\]')).last;
    var size = 0;
    try {
      size = await File(path).length();
    } on FileSystemException {
      return;
    }
    final message = Message(
      id: 'm${_nextId++}',
      chatId: chatId,
      senderJid: selfJid,
      text: name,
      sentAt: _now(),
      outgoing: true,
      attachment: Attachment(
        name: name,
        size: size,
        mime: mimeFromName(name),
        localPath: path,
        state: AttachmentState.ready,
        progress: 1,
      ),
    );
    _append(message);
    _later(tickDelay, () => _setStatus(message, MessageStatus.delivered));
  }

  @override
  Future<void> downloadAttachment(String chatId, String messageId) async {}

  @override
  Future<void> retryAttachment(String chatId, String messageId) async {}

  @override
  void cancelAttachment(String chatId, String messageId) {}

  @override
  Future<void> sendText(String chatId, String text, {String? replyTo}) async {
    final chat = _chats[chatId];
    final trimmed = text.trim();
    if (chat == null || trimmed.isEmpty) return;

    final message = Message(
      id: 'm${_nextId++}',
      chatId: chatId,
      senderJid: selfJid,
      text: trimmed,
      sentAt: _now(),
      outgoing: true,
      status: MessageStatus.sending,
      replyTo: replyTo,
    );
    _append(message);

    var delay = tickDelay;
    for (final status in [
      MessageStatus.sent,
      MessageStatus.delivered,
      MessageStatus.read,
    ]) {
      _later(delay, () => _setStatus(message, status));
      delay += tickDelay;
    }

    if (autoReply && chat.kind == ChatKind.direct && chat.peer != null) {
      _later(delay, () => _setTyping(chatId, true));
      _later(delay + tickDelay * 3, () {
        _setTyping(chatId, false);
        _append(
          Message(
            id: 'm${_nextId++}',
            chatId: chatId,
            senderJid: chat.peer!.jid,
            text: 'Got it 👍',
            sentAt: _now(),
            outgoing: false,
          ),
        );
      });
    }
  }

  @override
  Future<void> editMessage(String chatId, String messageId, String text) async {
    final body = text.trim();
    if (body.isEmpty) return;
    _update(
      chatId,
      messageId,
      (m) =>
          m.outgoing && m.isText ? m.copyWith(text: body, edited: true) : null,
    );
  }

  @override
  Future<void> deleteForEveryone(String chatId, String messageId) async =>
      _update(
        chatId,
        messageId,
        (m) => m.outgoing && !m.deleted ? m.asDeleted() : null,
      );

  @override
  void deleteForMe(String chatId, String messageId) {
    final list = _messages[chatId];
    if (list == null) return;
    list.removeWhere((m) => m.id == messageId);
    final chat = _chats[chatId]!;
    if (chat.lastMessage?.id == messageId) {
      _chats[chatId] = chat.withLastMessage(list.isEmpty ? null : list.last);
    }
    _notify();
  }

  @override
  Future<void> toggleReaction(
    String chatId,
    String messageId,
    String emoji,
  ) async => _update(chatId, messageId, (m) {
    if (m.deleted) return null;
    final mine = m.myReactions.contains(emoji)
        ? [
            for (final e in m.myReactions)
              if (e != emoji) e,
          ]
        : [...m.myReactions, emoji];
    return m.copyWith(myReactions: mine);
  });

  @override
  Future<void> markRead(String chatId) async {
    final chat = _chats[chatId];
    if (chat == null || chat.unreadCount == 0) return;
    _chats[chatId] = chat.copyWith(unreadCount: 0);
    _notify();
  }

  @override
  void setTyping(String chatId, bool typing) {}

  @override
  Future<void> acceptSafetyNumberChange(String chatId) async {}

  @override
  String openDirectChat(String jid) {
    for (final chat in _chats.values) {
      if (chat.peer?.jid == jid) return chat.id;
    }
    final id = 'c-$jid';
    final name = jid.split('@').first;
    _chats[id] = Chat(
      id: id,
      kind: ChatKind.direct,
      title: name,
      peer: Contact(jid: jid, name: name),
    );
    _notify();
    return id;
  }

  // --- groups (in memory) ---------------------------------------------------

  static GroupMember _member(String jid, GroupRole role) => GroupMember(
    jid: jid,
    name: jid.split('@').first,
    role: role,
    isSelf: jid == selfJid,
  );

  @override
  Stream<GroupDetails?> watchGroup(String chatId) =>
      _watch(() => _groups[chatId]);

  @override
  Stream<List<GroupInvite>> watchGroupInvites() =>
      _watch(() => const <GroupInvite>[]);

  @override
  Future<String> createGroup(String name, List<String> members) async {
    final id = 'g${_nextId++}';
    _groups[id] = GroupDetails(
      id: id,
      name: name,
      members: [
        _member(selfJid, GroupRole.owner),
        for (final m in members) _member(m, GroupRole.member),
      ],
      myRole: GroupRole.owner,
      joined: true,
    );
    _chats[id] = Chat(
      id: id,
      kind: ChatKind.group,
      title: name,
      memberCount: members.length + 1,
    );
    _notify();
    return id;
  }

  void _setGroup(String chatId, GroupDetails g) {
    _groups[chatId] = g;
    final chat = _chats[chatId];
    if (chat != null) {
      _chats[chatId] = chat.copyWith(
        title: g.name,
        memberCount: g.members.length,
      );
    }
    _notify();
  }

  @override
  Future<void> addGroupMembers(String chatId, List<String> jids) async {
    final g = _groups[chatId];
    if (g == null) return;
    final known = {for (final m in g.members) m.jid};
    _setGroup(
      chatId,
      GroupDetails(
        id: g.id,
        name: g.name,
        members: [
          ...g.members,
          for (final j in jids)
            if (!known.contains(j)) _member(j, GroupRole.member),
        ],
        myRole: g.myRole,
        joined: g.joined,
      ),
    );
  }

  @override
  Future<void> removeGroupMember(String chatId, String jid) async {
    final g = _groups[chatId];
    if (g == null) return;
    _setGroup(
      chatId,
      GroupDetails(
        id: g.id,
        name: g.name,
        members: [
          for (final m in g.members)
            if (m.jid != jid) m,
        ],
        myRole: g.myRole,
        joined: g.joined,
      ),
    );
  }

  @override
  Future<void> leaveGroup(String chatId) async {
    _groups.remove(chatId);
    _chats.remove(chatId);
    _messages.remove(chatId);
    _notify();
  }

  @override
  Future<void> renameGroup(String chatId, String name) async {
    final g = _groups[chatId];
    if (g == null) return;
    _setGroup(
      chatId,
      GroupDetails(
        id: g.id,
        name: name,
        members: g.members,
        myRole: g.myRole,
        joined: g.joined,
      ),
    );
  }

  @override
  Future<void> acceptGroupInvite(String room) async {}

  @override
  Future<void> declineGroupInvite(String room) async {}

  @override
  void dispose() {
    _disposed = true;
    for (final t in _timers) {
      t.cancel();
    }
    _changes.close();
  }

  // --- internals -----------------------------------------------------------

  /// Emits the current snapshot, then a fresh one after every change.
  Stream<T> _watch<T>(T Function() snapshot) {
    late final StreamController<T> controller;
    StreamSubscription<void>? sub;
    controller = StreamController<T>(
      onListen: () {
        controller.add(snapshot());
        sub = _changes.stream.listen(
          (_) => controller.add(snapshot()),
          onDone: controller.close,
        );
      },
      onCancel: () => sub?.cancel(),
    );
    return controller.stream;
  }

  List<Chat> _sortedChats() {
    final list = _chats.values.toList()
      ..sort((a, b) {
        final at = a.lastActivity, bt = b.lastActivity;
        if (at == null && bt == null) return a.title.compareTo(b.title);
        if (at == null) return 1;
        if (bt == null) return -1;
        return bt.compareTo(at);
      });
    return List.unmodifiable(list);
  }

  void _append(Message m) {
    (_messages[m.chatId] ??= []).add(m);
    final chat = _chats[m.chatId]!;
    _chats[m.chatId] = chat.copyWith(
      lastMessage: m,
      unreadCount: m.outgoing ? chat.unreadCount : chat.unreadCount + 1,
    );
    _notify();
  }

  void _setStatus(Message m, MessageStatus status) {
    final list = _messages[m.chatId];
    if (list == null) return;
    final i = list.indexWhere((x) => x.id == m.id);
    if (i < 0) return;
    final updated = list[i].copyWith(status: status);
    list[i] = updated;
    final chat = _chats[m.chatId]!;
    if (chat.lastMessage?.id == m.id) {
      _chats[m.chatId] = chat.copyWith(lastMessage: updated);
    }
    _notify();
  }

  /// Replaces message [id] by what [change] returns (null: no change).
  void _update(String chatId, String id, Message? Function(Message) change) {
    final list = _messages[chatId];
    final i = list?.indexWhere((m) => m.id == id) ?? -1;
    if (i < 0) return;
    final updated = change(list![i]);
    if (updated == null) return;
    list[i] = updated;
    final chat = _chats[chatId]!;
    if (chat.lastMessage?.id == id) {
      _chats[chatId] = chat.copyWith(lastMessage: updated);
    }
    _notify();
  }

  void _setTyping(String chatId, bool typing) {
    final chat = _chats[chatId];
    if (chat == null) return;
    _chats[chatId] = chat.copyWith(typing: typing);
    _notify();
  }

  void _later(Duration d, void Function() f) {
    _timers.add(
      Timer(d, () {
        if (!_disposed) f();
      }),
    );
  }

  void _notify() {
    if (!_disposed) _changes.add(null);
  }

  void _seed() {
    final now = _now();
    const rahim = Contact(
      jid: 'rahim@skylar',
      name: 'Rahim Uddin',
      online: true,
    );
    final nadia = Contact(
      jid: 'nadia@skylar',
      name: 'Nadia Islam',
      lastSeen: now.subtract(const Duration(minutes: 42)),
    );
    final omar = Contact(
      jid: 'omar@skylar',
      name: 'Omar Faruk',
      lastSeen: now.subtract(const Duration(hours: 5)),
    );
    const layla = Contact(jid: 'layla@skylar', name: 'ليلى حسن', online: true);

    void chat(
      Chat c,
      List<(String sender, String text, Duration ago)> msgs, {
      int unread = 0,
    }) {
      _chats[c.id] = c;
      for (final (sender, text, ago) in msgs) {
        final outgoing = sender == selfJid;
        _append(
          Message(
            id: 'm${_nextId++}',
            chatId: c.id,
            senderJid: sender,
            text: text,
            sentAt: now.subtract(ago),
            outgoing: outgoing,
            status: outgoing ? MessageStatus.read : MessageStatus.sent,
          ),
        );
      }
      _chats[c.id] = _chats[c.id]!.copyWith(unreadCount: unread);
    }

    chat(
      const Chat(
        id: 'c1',
        kind: ChatKind.direct,
        title: 'Rahim Uddin',
        peer: rahim,
      ),
      [
        (
          rahim.jid,
          'Are we still on for the demo tomorrow?',
          const Duration(minutes: 30),
        ),
        (
          selfJid,
          'Yes, 11am. I will bring the desktop build.',
          const Duration(minutes: 28),
        ),
        (
          rahim.jid,
          'Perfect. Does linking with the phone work yet?',
          const Duration(minutes: 3),
        ),
      ],
      unread: 1,
    );
    chat(
      Chat(id: 'c2', kind: ChatKind.direct, title: 'Nadia Islam', peer: nadia),
      [
        (selfJid, 'Sent you the LiveKit notes', const Duration(hours: 2)),
        (
          nadia.jid,
          'Thanks! Reading them now',
          const Duration(hours: 1, minutes: 50),
        ),
      ],
    );
    chat(
      const Chat(
        id: 'c3',
        kind: ChatKind.group,
        title: 'Skylar desktop team',
        memberCount: 6,
      ),
      [
        (
          omar.jid,
          'CI is green on all three OSes 🎉',
          const Duration(hours: 3),
        ),
        (
          nadia.jid,
          'Nice. Linux packaging next?',
          const Duration(hours: 2, minutes: 55),
        ),
        (
          omar.jid,
          'Yes, AppImage or deb, still deciding',
          const Duration(hours: 2, minutes: 40),
        ),
      ],
      unread: 3,
    );
    chat(
      const Chat(
        id: 'c4',
        kind: ChatKind.direct,
        title: 'ليلى حسن',
        peer: layla,
      ),
      [
        (layla.jid, 'مرحبا! هل وصلتك الملفات؟', const Duration(days: 1)),
        (selfJid, 'نعم، شكرًا', const Duration(days: 1)),
      ],
    );
    chat(
      Chat(id: 'c5', kind: ChatKind.direct, title: 'Omar Faruk', peer: omar),
      [(omar.jid, 'Call me when you are free', const Duration(days: 3))],
    );
  }
}
