import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 主题持久化：使用 SharedPreferences 的 `inklayer:theme` 键。
class ThemeModeStore {
  ThemeModeStore({this.preferences});

  static const String storageKey = 'inklayer:theme';

  /// 可注入的偏好存储（测试用）；为空时使用全局实例。
  final SharedPreferences? preferences;
  SharedPreferences? _cached;

  Future<SharedPreferences> _prefs() async {
    final injected = preferences;
    if (injected != null) {
      return injected;
    }
    return _cached ??= await SharedPreferences.getInstance();
  }

  Future<ThemeMode> load() async {
    try {
      final prefs = await _prefs();
      return decode(prefs.getString(storageKey));
    } catch (_) {
      return ThemeMode.system;
    }
  }

  Future<void> save(ThemeMode mode) async {
    final prefs = await _prefs();
    await prefs.setString(storageKey, mode.name);
  }

  static ThemeMode decode(String? value) {
    return switch (value) {
      'light' => ThemeMode.light,
      'dark' => ThemeMode.dark,
      _ => ThemeMode.system,
    };
  }
}

String themeModeLabel(ThemeMode mode) {
  return switch (mode) {
    ThemeMode.light => '浅色',
    ThemeMode.dark => '深色',
    ThemeMode.system => '跟随系统',
  };
}

IconData themeModeIcon(ThemeMode mode) {
  return switch (mode) {
    ThemeMode.light => Icons.light_mode_outlined,
    ThemeMode.dark => Icons.dark_mode_outlined,
    ThemeMode.system => Icons.brightness_auto_outlined,
  };
}

/// Vessel PDF 的 Material 3 深浅主题。
///
/// 深色背景贴近墨蓝 `#0B132B`，浅色使用暖白纸感；强调色为墨水蓝，
/// 不使用默认紫色。字体保持系统默认，桌面端使用紧凑密度。
class AppTheme {
  const AppTheme._();

  static const Color darkBackground = Color(0xFF0B132B);
  static const Color lightBackground = Color(0xFFFBF8F2);

  static ThemeData get light => _build(_lightScheme);
  static ThemeData get dark => _build(_darkScheme);

  static final ColorScheme _lightScheme =
      ColorScheme.fromSeed(
        seedColor: const Color(0xFF1C5A75),
        brightness: Brightness.light,
      ).copyWith(
        primary: const Color(0xFF16506B),
        onPrimary: Colors.white,
        primaryContainer: const Color(0xFFD6EAF3),
        onPrimaryContainer: const Color(0xFF06222F),
        secondary: const Color(0xFF8A6543),
        onSecondary: Colors.white,
        secondaryContainer: const Color(0xFFF3E4D2),
        onSecondaryContainer: const Color(0xFF2B1A0C),
        tertiary: const Color(0xFF3D6B58),
        onTertiary: Colors.white,
        tertiaryContainer: const Color(0xFFD6EADF),
        onTertiaryContainer: const Color(0xFF0B241A),
        surface: lightBackground,
        onSurface: const Color(0xFF17222B),
        onSurfaceVariant: const Color(0xFF536067),
        surfaceDim: const Color(0xFFDDD7CB),
        surfaceBright: const Color(0xFFFBF8F2),
        surfaceContainerLowest: Colors.white,
        surfaceContainerLow: const Color(0xFFF5F1E8),
        surfaceContainer: const Color(0xFFF1ECE2),
        surfaceContainerHigh: const Color(0xFFEBE5DA),
        surfaceContainerHighest: const Color(0xFFE4DED2),
        outline: const Color(0xFF7C878D),
        outlineVariant: const Color(0xFFD8D1C3),
        inverseSurface: const Color(0xFF2C3439),
        onInverseSurface: const Color(0xFFF3F0EA),
        inversePrimary: const Color(0xFF8FC7E0),
        error: const Color(0xFFB3261E),
        onError: Colors.white,
        errorContainer: const Color(0xFFF9DEDC),
        onErrorContainer: const Color(0xFF410E0B),
        shadow: Colors.black,
        scrim: Colors.black,
        surfaceTint: const Color(0xFF16506B),
      );

  static final ColorScheme _darkScheme =
      ColorScheme.fromSeed(
        seedColor: const Color(0xFF3C7E9B),
        brightness: Brightness.dark,
      ).copyWith(
        primary: const Color(0xFF8FC7E0),
        onPrimary: const Color(0xFF00344A),
        primaryContainer: const Color(0xFF1C4A62),
        onPrimaryContainer: const Color(0xFFCFEAF7),
        secondary: const Color(0xFFD9B48C),
        onSecondary: const Color(0xFF3B2A18),
        secondaryContainer: const Color(0xFF4B3825),
        onSecondaryContainer: const Color(0xFFF3E0C8),
        tertiary: const Color(0xFF9FCFB8),
        onTertiary: const Color(0xFF0B3728),
        tertiaryContainer: const Color(0xFF234C3C),
        onTertiaryContainer: const Color(0xFFBBEAD4),
        surface: darkBackground,
        onSurface: const Color(0xFFE6EAF2),
        onSurfaceVariant: const Color(0xFFA7B2C7),
        surfaceDim: const Color(0xFF080F23),
        surfaceBright: const Color(0xFF2B3A58),
        surfaceContainerLowest: const Color(0xFF070E20),
        surfaceContainerLow: const Color(0xFF101A33),
        surfaceContainer: const Color(0xFF14203B),
        surfaceContainerHigh: const Color(0xFF1A2846),
        surfaceContainerHighest: const Color(0xFF223253),
        outline: const Color(0xFF6B7A97),
        outlineVariant: const Color(0xFF2B3A58),
        inverseSurface: const Color(0xFFE2E7EF),
        onInverseSurface: const Color(0xFF1D2836),
        inversePrimary: const Color(0xFF16506B),
        error: const Color(0xFFF2B8B5),
        onError: const Color(0xFF601410),
        errorContainer: const Color(0xFF8C1D18),
        onErrorContainer: const Color(0xFFF9DEDC),
        shadow: Colors.black,
        scrim: Colors.black,
        surfaceTint: const Color(0xFF8FC7E0),
      );

  static ThemeData _build(ColorScheme scheme) {
    final base = ThemeData(
      useMaterial3: true,
      brightness: scheme.brightness,
      colorScheme: scheme,
      visualDensity: VisualDensity.compact,
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      scaffoldBackgroundColor: scheme.surface,
    );

    final applied = base.textTheme.apply(
      bodyColor: scheme.onSurface,
      displayColor: scheme.onSurface,
    );
    final text = applied.copyWith(
      headlineSmall: applied.headlineSmall?.copyWith(
        fontWeight: FontWeight.w700,
        letterSpacing: -0.4,
      ),
      titleLarge: applied.titleLarge?.copyWith(
        fontSize: 20,
        fontWeight: FontWeight.w700,
        letterSpacing: -0.2,
      ),
      titleMedium: applied.titleMedium?.copyWith(
        fontSize: 14.5,
        fontWeight: FontWeight.w600,
      ),
      titleSmall: applied.titleSmall?.copyWith(
        fontSize: 12.5,
        fontWeight: FontWeight.w600,
        letterSpacing: 0.1,
      ),
      bodyLarge: applied.bodyLarge?.copyWith(fontSize: 14.5),
      bodyMedium: applied.bodyMedium?.copyWith(fontSize: 13.2),
      bodySmall: applied.bodySmall?.copyWith(fontSize: 11.8),
      labelLarge: applied.labelLarge?.copyWith(
        fontSize: 13,
        fontWeight: FontWeight.w600,
      ),
      labelMedium: applied.labelMedium?.copyWith(
        fontSize: 11.5,
        fontWeight: FontWeight.w600,
      ),
      labelSmall: applied.labelSmall?.copyWith(
        fontSize: 10.5,
        fontWeight: FontWeight.w600,
        letterSpacing: 0.4,
      ),
    );

    final isDark = scheme.brightness == Brightness.dark;
    final fieldFill = scheme.surfaceContainerLowest;

    return base.copyWith(
      textTheme: text,
      primaryTextTheme: text,
      appBarTheme: AppBarThemeData(
        backgroundColor: scheme.surface,
        foregroundColor: scheme.onSurface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        titleTextStyle: text.titleMedium,
      ),
      cardTheme: CardThemeData(
        color: isDark ? scheme.surfaceContainerLow : Colors.white,
        surfaceTintColor: Colors.transparent,
        shadowColor: scheme.shadow.withValues(alpha: 0.16),
        elevation: 0,
        margin: EdgeInsets.zero,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.9)),
        ),
      ),
      inputDecorationTheme: InputDecorationThemeData(
        filled: true,
        fillColor: fieldFill,
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 12,
          vertical: 13,
        ),
        hintStyle: text.bodyMedium?.copyWith(
          color: scheme.onSurfaceVariant.withValues(alpha: 0.7),
        ),
        labelStyle: text.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
        floatingLabelStyle: text.labelMedium?.copyWith(color: scheme.primary),
        prefixIconColor: scheme.onSurfaceVariant,
        suffixIconColor: scheme.onSurfaceVariant,
        border: _inputBorder(scheme.outlineVariant, 1),
        enabledBorder: _inputBorder(scheme.outlineVariant, 1),
        focusedBorder: _inputBorder(scheme.primary, 1.5),
        errorBorder: _inputBorder(scheme.error, 1),
        focusedErrorBorder: _inputBorder(scheme.error, 1.5),
        errorStyle: text.bodySmall?.copyWith(color: scheme.error),
        helperStyle: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          minimumSize: const Size(0, 40),
          padding: const EdgeInsets.symmetric(horizontal: 16),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(9)),
          textStyle: text.labelLarge,
          elevation: 0,
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          minimumSize: const Size(0, 38),
          padding: const EdgeInsets.symmetric(horizontal: 14),
          foregroundColor: scheme.onSurface,
          side: BorderSide(color: scheme.outlineVariant),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(9)),
          textStyle: text.labelLarge,
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          minimumSize: const Size(0, 34),
          padding: const EdgeInsets.symmetric(horizontal: 10),
          foregroundColor: scheme.primary,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
          textStyle: text.labelLarge,
        ),
      ),
      iconButtonTheme: IconButtonThemeData(
        style: IconButton.styleFrom(
          foregroundColor: scheme.onSurfaceVariant,
          minimumSize: const Size(34, 34),
          padding: const EdgeInsets.all(7),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
          visualDensity: VisualDensity.compact,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: isDark ? scheme.surfaceContainerHigh : Colors.white,
        surfaceTintColor: Colors.transparent,
        elevation: 8,
        shadowColor: scheme.shadow.withValues(alpha: 0.24),
        menuPadding: const EdgeInsets.symmetric(vertical: 4, horizontal: 4),
        textStyle: text.bodyMedium,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(color: scheme.outlineVariant),
        ),
      ),
      tooltipTheme: TooltipThemeData(
        decoration: BoxDecoration(
          color: scheme.inverseSurface,
          borderRadius: BorderRadius.circular(6),
        ),
        textStyle: text.bodySmall?.copyWith(
          color: scheme.onInverseSurface,
          fontSize: 11.5,
        ),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
        waitDuration: const Duration(milliseconds: 450),
        preferBelow: false,
      ),
      dividerTheme: DividerThemeData(
        color: scheme.outlineVariant.withValues(alpha: 0.75),
        thickness: 1,
        space: 1,
      ),
      listTileTheme: ListTileThemeData(
        dense: true,
        contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
        horizontalTitleGap: 10,
        iconColor: scheme.onSurfaceVariant,
        textColor: scheme.onSurface,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      ),
      scrollbarTheme: ScrollbarThemeData(
        thickness: const WidgetStatePropertyAll<double>(6),
        radius: const Radius.circular(3),
        thumbColor: WidgetStateProperty.resolveWith((states) {
          final hovered =
              states.contains(WidgetState.hovered) ||
              states.contains(WidgetState.dragged);
          return scheme.onSurfaceVariant.withValues(
            alpha: hovered ? 0.5 : 0.28,
          );
        }),
        crossAxisMargin: 2,
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor: scheme.inverseSurface,
        contentTextStyle: text.bodyMedium?.copyWith(
          color: scheme.onInverseSurface,
        ),
        actionTextColor: scheme.inversePrimary,
        elevation: 6,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: isDark
            ? scheme.surfaceContainerHigh
            : scheme.surfaceContainerLowest,
        surfaceTintColor: Colors.transparent,
        elevation: 10,
        shadowColor: scheme.shadow.withValues(alpha: 0.28),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.8)),
        ),
        titleTextStyle: text.titleMedium?.copyWith(fontSize: 16),
        contentTextStyle: text.bodyMedium?.copyWith(
          color: scheme.onSurfaceVariant,
          height: 1.5,
        ),
      ),
      drawerTheme: DrawerThemeData(
        backgroundColor: scheme.surface,
        surfaceTintColor: Colors.transparent,
        scrimColor: scheme.scrim.withValues(alpha: isDark ? 0.62 : 0.42),
      ),
      progressIndicatorTheme: ProgressIndicatorThemeData(
        color: scheme.primary,
        circularTrackColor: scheme.outlineVariant.withValues(alpha: 0.35),
        linearTrackColor: scheme.outlineVariant.withValues(alpha: 0.35),
      ),
      textSelectionTheme: TextSelectionThemeData(
        cursorColor: scheme.primary,
        selectionColor: scheme.primary.withValues(alpha: 0.26),
        selectionHandleColor: scheme.primary,
      ),
    );
  }

  static OutlineInputBorder _inputBorder(Color color, double width) {
    return OutlineInputBorder(
      borderRadius: BorderRadius.circular(9),
      borderSide: BorderSide(color: color, width: width),
    );
  }
}
