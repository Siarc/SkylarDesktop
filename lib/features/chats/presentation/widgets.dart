import 'dart:typed_data';

import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/theme/app_theme.dart';
import '../domain/models.dart';

/// Gradient avatar with initials (or the [image]), optional group icon and
/// presence dot.
class ChatAvatar extends StatelessWidget {
  const ChatAvatar({
    super.key,
    required this.title,
    this.group = false,
    this.online = false,
    this.radius = 22,
    this.image,
  });

  final String title;
  final bool group;
  final bool online;
  final double radius;

  /// A profile photo, shown instead of the initials.
  final Uint8List? image;

  static String initials(String title) {
    final words = title.trim().split(RegExp(r'\s+')).where((w) => w.isNotEmpty);
    final letters = words.take(2).map((w) => w.characters.first.toUpperCase());
    final result = letters.join();
    return result.isEmpty ? '?' : result;
  }

  @override
  Widget build(BuildContext context) {
    final size = radius * 2;
    return SizedBox.square(
      dimension: size,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Container(
            width: size,
            height: size,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: SkylarColors.avatar(title),
            ),
            alignment: Alignment.center,
            clipBehavior: image != null ? Clip.antiAlias : Clip.none,
            child: image != null
                ? Image.memory(
                    image!,
                    width: size,
                    height: size,
                    fit: BoxFit.cover,
                    gaplessPlayback: true,
                    errorBuilder: (_, _, _) => const SizedBox.shrink(),
                  )
                : group
                ? Icon(Icons.groups_rounded, size: radius, color: Colors.white)
                : Text(
                    initials(title),
                    style: TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w600,
                      fontSize: radius * 0.72,
                      letterSpacing: 0.2,
                    ),
                  ),
          ),
          if (online)
            PositionedDirectional(
              end: -1,
              bottom: -1,
              child: PresenceDot(size: radius * 0.55),
            ),
        ],
      ),
    );
  }
}

class PresenceDot extends StatelessWidget {
  const PresenceDot({super.key, this.size = 12, this.color});

  final double size;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: color ?? SkylarColors.online,
        shape: BoxShape.circle,
        border: Border.all(color: context.surfaces.panel, width: 2.5),
      ),
    );
  }
}

class StatusTicks extends StatelessWidget {
  const StatusTicks({
    super.key,
    required this.status,
    this.size = 16,
    this.color,
  });

  final MessageStatus status;
  final double size;

  /// Colour for the not-yet-read states; read is always the read colour.
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final muted = color ?? context.surfaces.muted;
    final (icon, tint) = switch (status) {
      MessageStatus.sending => (Icons.schedule_rounded, muted),
      MessageStatus.sent => (Icons.done_rounded, muted),
      MessageStatus.delivered => (Icons.done_all_rounded, muted),
      MessageStatus.read => (Icons.done_all_rounded, SkylarColors.read),
      MessageStatus.failed => (
        Icons.error_outline_rounded,
        SkylarColors.danger,
      ),
    };
    return Icon(icon, size: size, color: tint, semanticLabel: status.name);
  }
}

/// Three bouncing dots.
class TypingDots extends StatefulWidget {
  const TypingDots({super.key, this.color, this.size = 6});

  final Color? color;
  final double size;

  @override
  State<TypingDots> createState() => _TypingDotsState();
}

class _TypingDotsState extends State<TypingDots>
    with SingleTickerProviderStateMixin {
  late final _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1100),
  )..repeat();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final color = widget.color ?? context.surfaces.muted;
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 0; i < 3; i++)
            Padding(
              padding: EdgeInsets.symmetric(horizontal: widget.size * 0.3),
              child: Transform.translate(
                offset: Offset(0, -_lift(i) * widget.size * 0.7),
                child: Container(
                  width: widget.size,
                  height: widget.size,
                  decoration: BoxDecoration(
                    color: color.withValues(alpha: 0.5 + 0.5 * _lift(i)),
                    shape: BoxShape.circle,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  double _lift(int i) {
    final t = (_controller.value - i * 0.15) % 1.0;
    return t < 0.3 ? Curves.easeOut.transform(1 - (t - 0.15).abs() / 0.15) : 0;
  }
}

/// The Skylar app mark: gradient tile with a stylised "S".
class SkylarLogo extends StatelessWidget {
  const SkylarLogo({super.key, this.size = 40});

  final double size;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        gradient: SkylarColors.brandGradient,
        borderRadius: BorderRadius.circular(size * 0.3),
        boxShadow: [
          BoxShadow(
            color: SkylarColors.brand.withValues(alpha: 0.35),
            blurRadius: size * 0.4,
            offset: Offset(0, size * 0.12),
          ),
        ],
      ),
      alignment: Alignment.center,
      child: Icon(
        Icons.chat_bubble_rounded,
        color: Colors.white,
        size: size * 0.5,
      ),
    );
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

/// Day separator label: Today, Yesterday, weekday, or full date.
String formatDayLabel(
  DateTime t,
  String locale, {
  required String today,
  required String yesterday,
  DateTime? now,
}) {
  final n = now ?? DateTime.now();
  final d0 = DateTime(n.year, n.month, n.day);
  final d = DateTime(t.year, t.month, t.day);
  final diff = d0.difference(d).inDays;
  if (diff == 0) return today;
  if (diff == 1) return yesterday;
  if (diff < 7) return DateFormat.EEEE(locale).format(t);
  return DateFormat.yMMMMd(locale).format(t);
}
