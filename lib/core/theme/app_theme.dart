import 'package:material_ui/material_ui.dart';

/// App-wide theme.
///
/// The seed colour is a placeholder until the Skylar brand colours arrive.
/// Swap [_seed] (or build explicit [ColorScheme]s) once they do.
abstract final class AppTheme {
  static const Color _seed = Color(0xFF0B8F7A);

  static ThemeData light() => _build(Brightness.light);
  static ThemeData dark() => _build(Brightness.dark);

  static ThemeData _build(Brightness brightness) {
    final scheme = ColorScheme.fromSeed(
      seedColor: _seed,
      brightness: brightness,
    );
    return ThemeData(
      colorScheme: scheme,
      // Desktop: denser controls, mouse-first.
      visualDensity: VisualDensity.compact,
      scaffoldBackgroundColor: scheme.surface,
      dividerTheme: DividerThemeData(
        color: scheme.outlineVariant,
        thickness: 1,
        space: 1,
      ),
      listTileTheme: const ListTileThemeData(
        contentPadding: EdgeInsetsDirectional.symmetric(horizontal: 16),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: scheme.surfaceContainerHighest,
        isDense: true,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(24),
          borderSide: BorderSide.none,
        ),
      ),
    );
  }
}

/// Chat-specific colours derived from the active [ColorScheme].
extension ChatColors on ColorScheme {
  Color get outgoingBubble => primaryContainer;
  Color get onOutgoingBubble => onPrimaryContainer;
  Color get incomingBubble => surfaceContainerHigh;
  Color get onIncomingBubble => onSurface;
  Color get readTick => brightness == Brightness.light
      ? const Color(0xFF2196F3)
      : const Color(0xFF64B5F6);
}
