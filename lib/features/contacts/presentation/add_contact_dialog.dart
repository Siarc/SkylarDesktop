import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../l10n/generated/app_localizations.dart';
import '../../account/data/phone_number.dart';
import '../../account/presentation/account_error_text.dart';
import '../application/contacts_controller.dart';

/// Adds a contact by phone number: normalized like sign-in, looked up on
/// the Skylar server, then added and asked. Returns the new contact's JID.
Future<String?> showAddContactDialog(BuildContext context) =>
    showDialog<String>(
      context: context,
      builder: (_) => const AddContactDialog(),
    );

class AddContactDialog extends ConsumerStatefulWidget {
  const AddContactDialog({super.key});

  static const countryCodeFieldKey = Key('add-contact-country-code');
  static const numberFieldKey = Key('add-contact-number');
  static const addButtonKey = Key('add-contact-add');

  @override
  ConsumerState<AddContactDialog> createState() => _AddContactDialogState();
}

class _AddContactDialogState extends ConsumerState<AddContactDialog> {
  final _countryCode = TextEditingController(text: '+880');
  final _number = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _countryCode.dispose();
    _number.dispose();
    super.dispose();
  }

  Future<void> _add() async {
    if (_busy) return;
    final l10n = AppLocalizations.of(context);
    final phone = toE164(countryCode: _countryCode.text, number: _number.text);
    if (phone == null) {
      setState(() => _error = l10n.phoneInvalid);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final result = await ref
          .read(contactsControllerProvider.notifier)
          .addByPhone(phone);
      if (!mounted) return;
      switch (result) {
        case ContactAdded(:final jid):
          final messenger = ScaffoldMessenger.maybeOf(context);
          final name = ref.read(contactsControllerProvider).nameOf(jid);
          Navigator.of(context).pop(jid);
          messenger?.showSnackBar(
            SnackBar(content: Text(l10n.contactsAdded(name))),
          );
        case ContactNotOnSkylar():
          setState(() => _error = l10n.contactsNotOnSkylar(phone));
        case ContactIsSelf():
          setState(() => _error = l10n.contactsAddSelf);
      }
    } catch (e) {
      if (mounted) setState(() => _error = accountErrorText(l10n, e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    return AlertDialog(
      title: Text(l10n.contactsAdd),
      content: SizedBox(
        width: 380,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(l10n.contactsAddBody),
            const SizedBox(height: 16),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: 88,
                  child: TextField(
                    key: AddContactDialog.countryCodeFieldKey,
                    controller: _countryCode,
                    enabled: !_busy,
                    decoration: InputDecoration(
                      labelText: l10n.phoneCountryCode,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: TextField(
                    key: AddContactDialog.numberFieldKey,
                    controller: _number,
                    enabled: !_busy,
                    autofocus: true,
                    keyboardType: TextInputType.phone,
                    decoration: InputDecoration(
                      labelText: l10n.phoneNumberLabel,
                    ),
                    onSubmitted: (_) => _add(),
                  ),
                ),
              ],
            ),
            if (_error != null) ...[
              const SizedBox(height: 12),
              Text(
                _error!,
                key: const ValueKey('add-contact-error'),
                style: TextStyle(color: theme.colorScheme.error),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: Text(l10n.cancel),
        ),
        FilledButton(
          key: AddContactDialog.addButtonKey,
          onPressed: _busy ? null : _add,
          child: _busy
              ? const SizedBox.square(
                  dimension: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Text(l10n.contactsAddButton),
        ),
      ],
    );
  }
}
