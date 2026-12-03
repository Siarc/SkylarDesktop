import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/theme/app_theme.dart';
import '../domain/models.dart';

class ChatAvatar extends StatelessWidget {
  const ChatAvatar({
    super.key,
    required this.title,
    this.group = false,
    this.online = false,
    this.radius = 22,
  });

  final String title;
  final bool group;
  final bool online;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final initial = title.characters.isEmpty
        ? '?'
        : title.characters.first.toUpperCase();
    return Stack(
      clipBehavior: Clip.none,
      children: [
        CircleAvatar(
          radius: radius,
          backgroundColor: scheme.secondaryContainer,
          foregroundColor: scheme.onSecondaryContainer,
          child: group
              ? Icon(Icons.group, size: radius)
              : Text(initial, style: TextStyle(fontSize: radius * 0.8)),
        ),
        if (online)
          PositionedDirectional(
            end: 0,
            bottom: 0,
            child: Container(
              width: radius * 0.5,
              height: radius * 0.5,
              decoration: BoxDecoration(
                color: Colors.green,
                shape: BoxShape.circle,
                border: Border.all(color: scheme.surface, width: 2),
              ),
            ),
          ),
      ],
    );
  }
}

class StatusTicks extends StatelessWidget {
  const StatusTicks({super.key, required this.status, this.size = 16});

  final MessageStatus status;
  final double size;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final muted = scheme.onSurfaceVariant;
    final (icon, color) = switch (status) {
      MessageStatus.sending => (Icons.schedule, muted),
      MessageStatus.sent => (Icons.done, muted),
      MessageStatus.delivered => (Icons.done_all, muted),
      MessageStatus.read => (Icons.done_all, scheme.readTick),
      MessageStatus.failed => (Icons.error_outline, scheme.error),
    };
    return Icon(icon, size: size, color: color, semanticLabel: status.name);
  }
}

/// Short timestamp for lists: time today, weekday this week, date otherwise.
String formatChatTime(DateTime t, String locale, {DateTime? now}) {
  final n = now ?? DateTime.now();
  final today = DateTime(n.year, n.month, n.day);
  final day = DateTime(t.year, t.month, t.day);
  final diff = today.difference(day).inDays;
  if (diff == 0) return DateFormat.Hm(locale).format(t);
  if (diff < 7) return DateFormat.E(locale).format(t);
  return DateFormat.yMd(locale).format(t);
}

String formatMessageTime(DateTime t, String locale) =>
    DateFormat.Hm(locale).format(t);
