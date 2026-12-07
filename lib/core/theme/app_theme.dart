import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

/// Skylar design tokens: one place for colour, radius and spacing.
///
/// The brand colours are placeholders until the real Skylar palette arrives;
/// change [SkylarColors] and everything follows.
abstract final class SkylarColors {
  static const brand = Color(0xFF4F6BED);
  static const brandEnd = Color(0xFF7C5CFA);
  static const online = Color(0xFF22C55E);
  static const danger = Color(0xFFEF4444);
  static const read = Color(0xFF38BDF8);

  static const brandGradient = LinearGradient(
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
    colors: [brand, brandEnd],
  );

  /// Stable per-name avatar gradients.
  static const _avatarPairs = [
    (Color(0xFF6366F1), Color(0xFF8B5CF6)),
    (Color(0xFF0EA5E9), Color(0xFF2563EB)),
    (Color(0xFF14B8A6), Color(0xFF0D9488)),
    (Color(0xFFF59E0B), Color(0xFFEA580C)),
    (Color(0xFFEC4899), Color(0xFFDB2777)),
    (Color(0xFF22C55E), Color(0xFF16A34A)),
    (Color(0xFFA855F7), Color(0xFF7C3AED)),
    (Color(0xFFF43F5E), Color(0xFFE11D48)),
  ];

  static LinearGradient avatar(String seed) {
    var hash = 0;
    for (final unit in seed.codeUnits) {
      hash = (hash * 31 + unit) & 0x7fffffff;
    }
    final (a, b) = _avatarPairs[hash % _avatarPairs.length];
    return LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: [a, b],
    );
  }
}

abstract final class SkylarRadius {
  static const sm = 8.0;
  static const md = 12.0;
  static const lg = 16.0;
  static const xl = 22.0;
  static const pill = 999.0;
}

/// Extra surface colours the Material scheme does not name.
@immutable
class SkylarSurfaces extends ThemeExtension<SkylarSurfaces> {
  const SkylarSurfaces({
    required this.sidebar,
    required this.panel,
    required this.canvas,
    required this.border,
    required this.incomingBubble,
    required this.onIncomingBubble,
    required this.muted,
    required this.stage,
  });

  /// Navigation sidebar.
  final Color sidebar;

  /// Chat list and other side panels.
  final Color panel;

  /// Conversation background.
  final Color canvas;
  final Color border;
  final Color incomingBubble;
  final Color onIncomingBubble;

  /// Secondary text.
  final Color muted;

  /// Call stage background (dark in both themes).
  final Color stage;

  static const light = SkylarSurfaces(
    sidebar: Color(0xFFEEF0F7),
    panel: Color(0xFFFFFFFF),
    canvas: Color(0xFFF6F7FB),
    border: Color(0xFFE6E8F0),
    incomingBubble: Color(0xFFFFFFFF),
    onIncomingBubble: Color(0xFF111827),
    muted: Color(0xFF6B7280),
    stage: Color(0xFF0B0D12),
  );

  static const dark = SkylarSurfaces(
    sidebar: Color(0xFF0C0E14),
    panel: Color(0xFF12151D),
    canvas: Color(0xFF0F1117),
    border: Color(0xFF232838),
    incomingBubble: Color(0xFF1C2030),
    onIncomingBubble: Color(0xFFE5E7EB),
    muted: Color(0xFF9097A6),
    stage: Color(0xFF07080C),
  );

  @override
  SkylarSurfaces copyWith() => this;

  @override
  SkylarSurfaces lerp(SkylarSurfaces? other, double t) {
    if (other == null) return this;
    return SkylarSurfaces(
      sidebar: Color.lerp(sidebar, other.sidebar, t)!,
      panel: Color.lerp(panel, other.panel, t)!,
      canvas: Color.lerp(canvas, other.canvas, t)!,
      border: Color.lerp(border, other.border, t)!,
      incomingBubble: Color.lerp(incomingBubble, other.incomingBubble, t)!,
      onIncomingBubble: Color.lerp(
        onIncomingBubble,
        other.onIncomingBubble,
        t,
      )!,
      muted: Color.lerp(muted, other.muted, t)!,
      stage: Color.lerp(stage, other.stage, t)!,
    );
  }
}

extension SkylarThemeX on BuildContext {
  SkylarSurfaces get surfaces =>
      Theme.of(this).extension<SkylarSurfaces>() ?? SkylarSurfaces.light;
}

/// On macOS the window has a transparent title bar over the content; this is
/// the height kept clear for the traffic-light buttons.
double get macTitlebarInset =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS ? 28 : 0;

abstract final class AppTheme {
  static ThemeData light() => _build(Brightness.light);
  static ThemeData dark() => _build(Brightness.dark);

  static ThemeData _build(Brightness brightness) {
    final isDark = brightness == Brightness.dark;
    final surfaces = isDark ? SkylarSurfaces.dark : SkylarSurfaces.light;
    final scheme =
        ColorScheme.fromSeed(
          seedColor: SkylarColors.brand,
          brightness: brightness,
        ).copyWith(
          primary: isDark ? const Color(0xFF7B8CFF) : SkylarColors.brand,
          onPrimary: Colors.white,
          surface: surfaces.panel,
          error: SkylarColors.danger,
          outlineVariant: surfaces.border,
        );

    final base = ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      brightness: brightness,
      visualDensity: VisualDensity.standard,
      scaffoldBackgroundColor: surfaces.canvas,
      splashFactory: InkSparkle.splashFactory,
      extensions: [surfaces],
    );
    final text = base.textTheme.apply(
      bodyColor: isDark ? const Color(0xFFE5E7EB) : const Color(0xFF111827),
      displayColor: isDark ? Colors.white : const Color(0xFF0B1020),
    );

    return base.copyWith(
      textTheme: text.copyWith(
        headlineSmall: text.headlineSmall?.copyWith(
          fontWeight: FontWeight.w700,
          letterSpacing: -0.4,
        ),
        titleLarge: text.titleLarge?.copyWith(
          fontWeight: FontWeight.w700,
          letterSpacing: -0.3,
        ),
        titleMedium: text.titleMedium?.copyWith(fontWeight: FontWeight.w600),
      ),
      dividerTheme: DividerThemeData(
        color: surfaces.border,
        thickness: 1,
        space: 1,
      ),
      cardTheme: CardThemeData(
        elevation: 0,
        color: surfaces.panel,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(SkylarRadius.lg),
          side: BorderSide(color: surfaces.border),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: isDark ? const Color(0xFF1A1E2A) : const Color(0xFFF1F3F9),
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 16,
          vertical: 12,
        ),
        hintStyle: TextStyle(color: surfaces.muted),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(SkylarRadius.md),
          borderSide: BorderSide.none,
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(SkylarRadius.md),
          borderSide: BorderSide(color: scheme.primary, width: 1.5),
        ),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          minimumSize: const Size(0, 42),
          padding: const EdgeInsets.symmetric(horizontal: 20),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(SkylarRadius.md),
          ),
          textStyle: const TextStyle(fontWeight: FontWeight.w600),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          minimumSize: const Size(0, 42),
          side: BorderSide(color: surfaces.border),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(SkylarRadius.md),
          ),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(SkylarRadius.sm),
          ),
        ),
      ),
      iconButtonTheme: IconButtonThemeData(
        style: IconButton.styleFrom(
          foregroundColor: isDark
              ? const Color(0xFFC9CED9)
              : const Color(0xFF4B5563),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(SkylarRadius.md),
          ),
        ),
      ),
      chipTheme: base.chipTheme.copyWith(
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(SkylarRadius.pill),
        ),
        side: BorderSide(color: surfaces.border),
        showCheckmark: false,
        labelStyle: text.labelLarge,
      ),
      segmentedButtonTheme: SegmentedButtonThemeData(
        style: SegmentedButton.styleFrom(
          side: BorderSide(color: surfaces.border),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(SkylarRadius.md),
          ),
        ),
      ),
      tooltipTheme: TooltipThemeData(
        waitDuration: const Duration(milliseconds: 400),
        decoration: BoxDecoration(
          color: isDark ? const Color(0xFF2A2F3E) : const Color(0xFF1F2430),
          borderRadius: BorderRadius.circular(SkylarRadius.sm),
        ),
        textStyle: const TextStyle(color: Colors.white, fontSize: 12),
      ),
      listTileTheme: const ListTileThemeData(
        contentPadding: EdgeInsetsDirectional.symmetric(horizontal: 12),
      ),
      scrollbarTheme: ScrollbarThemeData(
        thickness: const WidgetStatePropertyAll(6),
        radius: const Radius.circular(3),
        thumbColor: WidgetStatePropertyAll(
          surfaces.muted.withValues(alpha: 0.35),
        ),
      ),
    );
  }
}
