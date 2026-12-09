import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/config/dev_config.dart';
import '../../../core/theme/app_theme.dart';
import '../../../l10n/generated/app_localizations.dart';
import '../../contacts/application/contacts_controller.dart';
import '../application/chat_providers.dart';
import '../domain/models.dart';
import 'widgets.dart';

/// People who can be picked as group members: roster contacts (phone
/// sign-in), else the fixed developer contacts.
List<(String jid, String name)> groupCandidates(WidgetRef ref) {
  final contacts = ref.read(contactsControllerProvider);
  final jids = contacts.enabled && contacts.roster.isNotEmpty
      ? contacts.roster.keys.where((j) => !contacts.isBlocked(j)).toList()
      : DevConfig.devContacts.where((j) => j != contacts.self).toList();
  final list = [for (final j in jids) (j, contacts.nameOf(j))]
    ..sort((a, b) => a.$2.toLowerCase().compareTo(b.$2.toLowerCase()));
  return list;
}

/// The name to show for the sender of group message [m]: their contact
/// name when known, else their nick in the room, else their account's
/// user part.
String groupSenderName(Message m, ContactsState contacts) {
  final jid = m.senderJid;
  if (contacts.enabled && contacts.knows(jid)) return contacts.nameOf(jid);
  final nick = m.senderName?.trim();
  if (nick != null && nick.isNotEmpty) return nick;
  final local = jid.split('@').first.split('/').last;
  return local.isEmpty ? jid : local[0].toUpperCase() + local.substring(1);
}

/// The line shown for a group event ([Message.groupEvent]); [name] is the
/// member it is about.
String groupEventText(Message m, String name, AppLocalizations l10n) =>
    switch (m.groupEvent) {
      GroupEvent.memberLeft => l10n.groupMemberLeft(name),
      null => m.text,
    };

void _showError(BuildContext context, String text) =>
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text(text), duration: const Duration(seconds: 4)),
    );

/// Asks for a name and members, creates the group and opens it.
Future<void> showCreateGroupDialog(BuildContext context, WidgetRef ref) async {
  final result = await showDialog<(String, List<String>)>(
    context: context,
    builder: (_) =>
        _MembersDialog(candidates: groupCandidates(ref), withName: true),
  );
  if (result == null || !context.mounted) return;
  final (name, members) = result;
  try {
    final id = await ref
        .read(chatRepositoryProvider)
        .createGroup(name, members);
    if (context.mounted) context.go('/chats/${Uri.encodeComponent(id)}');
  } catch (_) {
    if (context.mounted) {
      _showError(context, AppLocalizations.of(context).groupCreateFailed);
    }
  }
}

/// Picks more members for group [chatId] and adds them.
Future<void> showAddMembersDialog(
  BuildContext context,
  WidgetRef ref,
  String chatId,
) async {
  final group = ref.read(groupDetailsProvider(chatId)).value;
  final existing = {for (final m in group?.members ?? const []) m.jid};
  final result = await showDialog<(String, List<String>)>(
    context: context,
    builder: (_) => _MembersDialog(
      candidates: [
        for (final c in groupCandidates(ref))
          if (!existing.contains(c.$1)) c,
      ],
      withName: false,
    ),
  );
  if (result == null || result.$2.isEmpty || !context.mounted) return;
  try {
    await ref.read(chatRepositoryProvider).addGroupMembers(chatId, result.$2);
  } catch (_) {
    if (context.mounted) {
      _showError(context, AppLocalizations.of(context).groupAddFailed);
    }
  }
}

/// A group's name (create only) and a member picker: contacts as check
/// boxes plus any account typed in.
class _MembersDialog extends StatefulWidget {
  const _MembersDialog({required this.candidates, required this.withName});

  final List<(String, String)> candidates;
  final bool withName;

  @override
  State<_MembersDialog> createState() => _MembersDialogState();
}

class _MembersDialogState extends State<_MembersDialog> {
  final _name = TextEditingController();
  final _account = TextEditingController();
  final Set<String> _picked = {};
  late final List<(String, String)> _candidates = [...widget.candidates];

  @override
  void dispose() {
    _name.dispose();
    _account.dispose();
    super.dispose();
  }

  void _addAccount() {
    final jid = _account.text.trim().toLowerCase();
    if (!jid.contains('@') || jid.startsWith('@') || jid.endsWith('@')) return;
    setState(() {
      if (!_candidates.any((c) => c.$1 == jid)) {
        _candidates.add((jid, jid.split('@').first));
      }
      _picked.add(jid);
      _account.clear();
    });
  }

  bool get _valid =>
      widget.withName ? _name.text.trim().isNotEmpty : _picked.isNotEmpty;

  void _submit() {
    if (!_valid) return;
    Navigator.pop(context, (
      _name.text.trim(),
      [
        for (final c in _candidates)
          if (_picked.contains(c.$1)) c.$1,
      ],
    ));
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    return AlertDialog(
      key: const ValueKey('group-members-dialog'),
      title: Text(widget.withName ? l10n.groupNew : l10n.groupAddMembers),
      content: SizedBox(
        width: 380,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (widget.withName) ...[
              TextField(
                key: const ValueKey('group-name-field'),
                controller: _name,
                autofocus: true,
                decoration: InputDecoration(labelText: l10n.groupNameLabel),
                onChanged: (_) => setState(() {}),
              ),
              const SizedBox(height: 16),
              Text(l10n.groupPickMembers, style: theme.textTheme.titleSmall),
              const SizedBox(height: 4),
            ],
            if (_candidates.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Text(
                  l10n.groupNoContacts,
                  style: TextStyle(color: context.surfaces.muted),
                ),
              )
            else
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 260),
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    for (final (jid, name) in _candidates)
                      CheckboxListTile(
                        key: ValueKey('group-pick-$jid'),
                        value: _picked.contains(jid),
                        controlAffinity: ListTileControlAffinity.leading,
                        contentPadding: EdgeInsets.zero,
                        title: Text(name),
                        subtitle: Text(jid, textDirection: TextDirection.ltr),
                        onChanged: (v) => setState(
                          () => v == true
                              ? _picked.add(jid)
                              : _picked.remove(jid),
                        ),
                      ),
                  ],
                ),
              ),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const ValueKey('group-account-field'),
                    controller: _account,
                    textDirection: TextDirection.ltr,
                    decoration: InputDecoration(
                      hintText: l10n.groupAddByAccount,
                    ),
                    onSubmitted: (_) => _addAccount(),
                  ),
                ),
                IconButton(
                  key: const ValueKey('group-account-add'),
                  tooltip: l10n.groupAdd,
                  icon: const Icon(Icons.person_add_alt_1_outlined),
                  onPressed: _addAccount,
                ),
              ],
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(l10n.cancel),
        ),
        FilledButton(
          key: const ValueKey('group-submit'),
          onPressed: _valid ? _submit : null,
          child: Text(widget.withName ? l10n.groupCreate : l10n.groupAdd),
        ),
      ],
    );
  }
}

enum _GroupAction { members, add, rename, leave }

/// The group chat header's menu: members, add members, rename (owners and
/// admins) and leave.
class GroupMenuButton extends ConsumerWidget {
  const GroupMenuButton({super.key, required this.chatId});

  final String chatId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final group = ref.watch(groupDetailsProvider(chatId)).value;
    final manage = group?.canManage ?? false;
    return PopupMenuButton<_GroupAction>(
      key: const ValueKey('group-menu'),
      tooltip: l10n.groupMenu,
      icon: const Icon(Icons.more_vert_rounded),
      onSelected: (action) => switch (action) {
        _GroupAction.members => showGroupMembers(context, chatId),
        _GroupAction.add => showAddMembersDialog(context, ref, chatId),
        _GroupAction.rename => _rename(context, ref, group),
        _GroupAction.leave => _leave(context, ref, group),
      },
      itemBuilder: (_) => [
        PopupMenuItem(
          value: _GroupAction.members,
          child: Text(l10n.groupMembersTitle),
        ),
        if (manage) ...[
          PopupMenuItem(
            value: _GroupAction.add,
            child: Text(l10n.groupAddMembers),
          ),
          PopupMenuItem(
            value: _GroupAction.rename,
            child: Text(l10n.groupRename),
          ),
        ],
        PopupMenuItem(value: _GroupAction.leave, child: Text(l10n.groupLeave)),
      ],
    );
  }

  Future<void> _rename(
    BuildContext context,
    WidgetRef ref,
    GroupDetails? group,
  ) async {
    final l10n = AppLocalizations.of(context);
    final name = await showDialog<String>(
      context: context,
      builder: (_) => _RenameDialog(name: group?.name ?? ''),
    );
    if (name == null || name.trim().isEmpty || !context.mounted) return;
    try {
      await ref.read(chatRepositoryProvider).renameGroup(chatId, name);
    } catch (_) {
      if (context.mounted) _showError(context, l10n.groupRenameFailed);
    }
  }

  Future<void> _leave(
    BuildContext context,
    WidgetRef ref,
    GroupDetails? group,
  ) async {
    final l10n = AppLocalizations.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        content: Text(l10n.groupLeaveConfirm(group?.name ?? '')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            key: const ValueKey('group-leave-confirm'),
            onPressed: () => Navigator.pop(context, true),
            child: Text(l10n.groupLeave),
          ),
        ],
      ),
    );
    if (ok != true || !context.mounted) return;
    // Away from the chat first: it disappears when left.
    final repo = ref.read(chatRepositoryProvider);
    context.go('/chats');
    await repo.leaveGroup(chatId);
  }
}

/// The member list of group [chatId] in a dialog.
Future<void> showGroupMembers(BuildContext context, String chatId) =>
    showDialog<void>(
      context: context,
      builder: (_) => GroupMembersDialog(chatId: chatId),
    );

/// Members with their rank and presence; owners and admins can add and
/// remove members.
class GroupMembersDialog extends ConsumerWidget {
  const GroupMembersDialog({super.key, required this.chatId});

  final String chatId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final group = ref.watch(groupDetailsProvider(chatId)).value;
    final contacts = ref.watch(contactsControllerProvider);
    final members = group?.members ?? const <GroupMember>[];
    return AlertDialog(
      key: const ValueKey('group-members'),
      title: Text(
        '${l10n.groupMembersTitle} · ${l10n.chatsMembers(members.length)}',
      ),
      content: SizedBox(
        width: 380,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 420),
          child: ListView(
            shrinkWrap: true,
            children: [
              for (final m in members)
                _MemberTile(
                  member: m,
                  isSelf: m.isSelf,
                  name: contacts.enabled ? contacts.nameOf(m.jid) : m.name,
                  canRemove: _canRemove(group!, m),
                  onRemove: () => _remove(context, ref, m),
                ),
            ],
          ),
        ),
      ),
      actions: [
        if (group?.canManage ?? false)
          TextButton.icon(
            key: const ValueKey('group-members-add'),
            icon: const Icon(Icons.person_add_alt_1_outlined),
            label: Text(l10n.groupAddMembers),
            onPressed: () => showAddMembersDialog(context, ref, chatId),
          ),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(MaterialLocalizations.of(context).closeButtonLabel),
        ),
      ],
    );
  }

  /// Owners remove anyone but themselves; admins remove plain members.
  static bool _canRemove(GroupDetails g, GroupMember m) {
    if (!g.canManage || m.isSelf) return false;
    if (m.role == GroupRole.owner) return false;
    return g.myRole == GroupRole.owner || m.role == GroupRole.member;
  }

  Future<void> _remove(
    BuildContext context,
    WidgetRef ref,
    GroupMember m,
  ) async {
    final l10n = AppLocalizations.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        content: Text(l10n.groupRemoveConfirm(m.name)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            key: const ValueKey('group-remove-confirm'),
            onPressed: () => Navigator.pop(context, true),
            child: Text(l10n.groupRemove),
          ),
        ],
      ),
    );
    if (ok != true || !context.mounted) return;
    try {
      await ref.read(chatRepositoryProvider).removeGroupMember(chatId, m.jid);
    } catch (_) {
      if (context.mounted) _showError(context, l10n.groupRemoveFailed);
    }
  }
}

class _MemberTile extends StatelessWidget {
  const _MemberTile({
    required this.member,
    required this.isSelf,
    required this.name,
    required this.canRemove,
    required this.onRemove,
  });

  final GroupMember member;
  final bool isSelf;
  final String name;
  final bool canRemove;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final role = switch (member.role) {
      GroupRole.owner => l10n.groupRoleOwner,
      GroupRole.admin => l10n.groupRoleAdmin,
      GroupRole.member => null,
    };
    return ListTile(
      key: ValueKey('group-member-${member.jid}'),
      contentPadding: EdgeInsets.zero,
      leading: ChatAvatar(title: name, online: member.online, radius: 18),
      title: Text(isSelf ? l10n.chatsYou : name),
      subtitle: Text(member.jid, textDirection: TextDirection.ltr),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (role != null)
            Text(
              role,
              style: Theme.of(context).textTheme.labelSmall
                  ?.copyWith(color: Theme.of(context).colorScheme.primary),
            ),
          if (canRemove)
            IconButton(
              key: ValueKey('group-remove-${member.jid}'),
              tooltip: l10n.groupRemoveMember,
              icon: const Icon(Icons.person_remove_outlined),
              onPressed: onRemove,
            ),
        ],
      ),
    );
  }
}

/// Invitations from people who aren't contacts, above the chat list.
class GroupInvitesBanner extends ConsumerWidget {
  const GroupInvitesBanner({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final invites = ref.watch(groupInvitesProvider).value ?? const [];
    if (invites.isEmpty) return const SizedBox.shrink();
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final contacts = ref.watch(contactsControllerProvider);
    return Column(
      children: [
        for (final invite in invites)
          Container(
            key: ValueKey('group-invite-${invite.room}'),
            margin: const EdgeInsets.fromLTRB(12, 4, 12, 4),
            padding: const EdgeInsetsDirectional.fromSTEB(12, 8, 4, 8),
            decoration: BoxDecoration(
              color: theme.colorScheme.primary.withValues(alpha: 0.08),
              borderRadius: BorderRadius.circular(SkylarRadius.md),
            ),
            child: Row(
              children: [
                const Icon(Icons.group_add_outlined, size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    l10n.groupInviteFrom(contacts.nameOf(invite.from)),
                    style: theme.textTheme.bodySmall,
                  ),
                ),
                TextButton(
                  onPressed: () => ref
                      .read(chatRepositoryProvider)
                      .declineGroupInvite(invite.room),
                  child: Text(l10n.groupInviteDecline),
                ),
                FilledButton(
                  onPressed: () => ref
                      .read(chatRepositoryProvider)
                      .acceptGroupInvite(invite.room),
                  child: Text(l10n.groupInviteJoin),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

class _RenameDialog extends StatefulWidget {
  const _RenameDialog({required this.name});

  final String name;

  @override
  State<_RenameDialog> createState() => _RenameDialogState();
}

class _RenameDialogState extends State<_RenameDialog> {
  late final _controller = TextEditingController(text: widget.name);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return AlertDialog(
      title: Text(l10n.groupRename),
      content: TextField(
        key: const ValueKey('group-rename-field'),
        controller: _controller,
        autofocus: true,
        decoration: InputDecoration(labelText: l10n.groupNameLabel),
        onSubmitted: (v) => Navigator.pop(context, v),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(l10n.cancel),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, _controller.text),
          child: Text(l10n.groupRenameSave),
        ),
      ],
    );
  }
}
