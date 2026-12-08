import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/theme/app_theme.dart';
import '../../../l10n/generated/app_localizations.dart';
import '../../chats/presentation/widgets.dart';
import '../application/contacts_controller.dart';
import '../data/avatar_image.dart';

/// Picks an image file (null when cancelled). Tests replace it.
final avatarPickerProvider = Provider<Future<Uint8List?> Function()>(
  (ref) => pickAvatarFile,
);

/// Turns a picked image into a vCard avatar (JPEG, at most 48 KiB).
final avatarPreparerProvider = Provider<Future<Uint8List> Function(Uint8List)>(
  (ref) => prepareAvatar,
);

/// Settings → Profile: our display name and photo, stored in our vCard,
/// which contacts read.
class ProfilePage extends ConsumerStatefulWidget {
  const ProfilePage({super.key});

  static const nameFieldKey = Key('profile-name');
  static const saveButtonKey = Key('profile-save');

  @override
  ConsumerState<ProfilePage> createState() => _ProfilePageState();
}

class _ProfilePageState extends ConsumerState<ProfilePage> {
  final _name = TextEditingController();
  Uint8List? _avatar;
  bool _loading = true;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    Future.microtask(_load);
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final contacts = ref.read(contactsControllerProvider);
    if (!contacts.enabled) {
      setState(() => _loading = false);
      return;
    }
    try {
      final profile = await ref
          .read(contactsControllerProvider.notifier)
          .loadOwnProfile();
      if (!mounted) return;
      setState(() {
        _name.text = profile.name ?? '';
        _avatar = profile.avatar;
      });
    } catch (_) {
      if (mounted) {
        setState(() => _error = AppLocalizations.of(context).profileLoadFailed);
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _pick() async {
    final l10n = AppLocalizations.of(context);
    try {
      final picked = await ref.read(avatarPickerProvider)();
      if (picked == null || !mounted) return;
      setState(() => _busy = true);
      final avatar = await ref.read(avatarPreparerProvider)(picked);
      if (mounted) {
        setState(() {
          _avatar = avatar;
          _error = null;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _error = l10n.profilePhotoInvalid);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _save() async {
    final l10n = AppLocalizations.of(context);
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await ref
          .read(contactsControllerProvider.notifier)
          .saveOwnProfile(
            name: _name.text,
            avatar: _avatar,
            avatarType: _avatar == null ? null : 'image/jpeg',
          );
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)
            ?.showSnackBar(SnackBar(content: Text(l10n.profileSaved)));
      }
    } catch (_) {
      if (mounted) setState(() => _error = l10n.profileSaveFailed);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final surfaces = context.surfaces;
    final enabled = ref.watch(
      contactsControllerProvider.select((s) => s.enabled),
    );

    return ColoredBox(
      color: surfaces.canvas,
      child: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 680),
          child: ListView(
            padding: EdgeInsets.fromLTRB(32, macTitlebarInset + 20, 32, 40),
            children: [
              Row(
                children: [
                  IconButton(
                    tooltip: MaterialLocalizations.of(context)
                        .backButtonTooltip,
                    icon: const BackButtonIcon(),
                    onPressed: () => context.go('/settings'),
                  ),
                  const SizedBox(width: 4),
                  Text(
                    l10n.settingsProfile,
                    style: theme.textTheme.headlineSmall,
                  ),
                ],
              ),
              const SizedBox(height: 24),
              if (!enabled)
                Text(
                  l10n.contactsUnavailable,
                  style: TextStyle(color: surfaces.muted),
                )
              else if (_loading)
                const Center(child: CircularProgressIndicator())
              else
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Center(
                          child: ChatAvatar(
                            key: const ValueKey('profile-avatar'),
                            title: _name.text.isEmpty ? '?' : _name.text,
                            image: _avatar,
                            radius: 48,
                          ),
                        ),
                        const SizedBox(height: 12),
                        Wrap(
                          alignment: WrapAlignment.center,
                          spacing: 8,
                          children: [
                            OutlinedButton.icon(
                              key: const ValueKey('profile-change-photo'),
                              icon: const Icon(Icons.photo_camera_outlined),
                              label: Text(l10n.profileChangePhoto),
                              onPressed: _busy ? null : _pick,
                            ),
                            if (_avatar != null)
                              TextButton(
                                onPressed: _busy
                                    ? null
                                    : () => setState(() => _avatar = null),
                                child: Text(l10n.profileRemovePhoto),
                              ),
                          ],
                        ),
                        const SizedBox(height: 20),
                        TextField(
                          key: ProfilePage.nameFieldKey,
                          controller: _name,
                          enabled: !_busy,
                          maxLength: 64,
                          decoration: InputDecoration(
                            labelText: l10n.profileName,
                            helperText: l10n.profileNameHint,
                          ),
                          onChanged: (_) => setState(() {}),
                        ),
                        if (_error != null) ...[
                          const SizedBox(height: 8),
                          Text(
                            _error!,
                            style: TextStyle(color: theme.colorScheme.error),
                          ),
                        ],
                        const SizedBox(height: 16),
                        Align(
                          alignment: AlignmentDirectional.centerEnd,
                          child: FilledButton(
                            key: ProfilePage.saveButtonKey,
                            onPressed: _busy ? null : _save,
                            child: Text(l10n.profileSave),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
