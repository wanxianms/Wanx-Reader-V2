import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:chinese_font_library/chinese_font_library.dart';
import 'package:flex_color_scheme/flex_color_scheme.dart';
import 'package:flutter/material.dart';

/// App theme. V2 UI refactor: one component language everywhere —
/// tonal grouped surfaces, 16dp cards, pill chips, filled search
/// fields, 48dp minimum touch targets — derived from the seed
/// colour so light / dark / true-black stay in sync. E-ink keeps
/// flat white surfaces and no motion.
ThemeData colorSchema(
  Prefs prefsNotifier,
  BuildContext context,
  Brightness brightness,
) {
  brightness = prefsNotifier.eInkMode
      ? Brightness.light
      : switch (prefsNotifier.themeMode) {
          ThemeMode.light => Brightness.light,
          ThemeMode.dark => Brightness.dark,
          ThemeMode.system => MediaQuery.platformBrightnessOf(context),
        };
  Color seedColor = prefsNotifier.themeColor;
  final isDark = brightness == Brightness.dark;
  final isEinkMode = prefsNotifier.eInkMode;
  final trueDark = isDark && prefsNotifier.trueDarkMode;

  final lightGroupedBackground = const Color(0xFFF2F2F7);
  final darkGroupedBackground =
      trueDark ? const Color(0xFF000000) : const Color(0xFF1C1C1E);
  final groupedBackgroundColor = isEinkMode
      ? Colors.white
      : isDark
          ? darkGroupedBackground
          : lightGroupedBackground;

  final colorScheme = isEinkMode
      ? const ColorScheme.light(
          primary: Colors.black,
          onPrimary: Colors.white,
          primaryContainer: Colors.grey,
          onPrimaryContainer: Colors.black,
          secondary: Colors.grey,
          onSecondary: Colors.white,
          secondaryContainer: Colors.black12,
          onSecondaryContainer: Colors.black,
          surface: Colors.white,
          onSurface: Colors.black,
          surfaceContainerLowest: Colors.white,
          surfaceContainerLow: Colors.white,
          surfaceContainer: Colors.white,
          surfaceContainerHigh: Color(0xFFF2F2F2),
          surfaceContainerHighest: Color(0xFFE5E5E5),
          outline: Colors.black54,
          outlineVariant: Colors.black26,
        )
      : switch (brightness) {
          Brightness.light => ColorScheme.fromSeed(
              seedColor: seedColor,
              brightness: Brightness.light,
              surface: lightGroupedBackground,
              surfaceContainerLowest: const Color(0xFFFFFFFF),
              surfaceContainerLow: const Color(0xFFFAFAFC),
              surfaceContainer: const Color(0xFFFFFFFF),
              surfaceContainerHigh: const Color(0xFFEDEDF2),
              surfaceContainerHighest: const Color(0xFFE4E4EA),
              // HIG semantic labels (color.md): seed-derived greys
              // can drop under 4.5:1 for secondary text.
              onSurface: WanxSemantic.labelLight,
              onSurfaceVariant: WanxSemantic.secondaryLabelLight,
            ),
          // Layered greys (not pure black unless true-dark is on) so
          // cards, chips and placeholders stay distinguishable.
          Brightness.dark => ColorScheme.fromSeed(
              seedColor: seedColor,
              brightness: Brightness.dark,
              surface: darkGroupedBackground,
              surfaceContainerLowest:
                  trueDark ? const Color(0xFF000000) : const Color(0xFF141416),
              surfaceContainerLow:
                  trueDark ? const Color(0xFF0A0A0A) : const Color(0xFF242426),
              surfaceContainer:
                  trueDark ? const Color(0xFF121212) : const Color(0xFF2C2C2E),
              surfaceContainerHigh:
                  trueDark ? const Color(0xFF1C1C1E) : const Color(0xFF3A3A3C),
              surfaceContainerHighest:
                  trueDark ? const Color(0xFF2C2C2E) : const Color(0xFF48484A),
              onSurface: WanxSemantic.labelDark,
              onSurfaceVariant: WanxSemantic.secondaryLabelDark,
            ),
        };

  ThemeData themeData = isEinkMode
      ? FlexThemeData.light(
          useMaterial3: true,
          swapLegacyOnMaterial3: true,
          colorScheme: colorScheme)
      : switch (brightness) {
          Brightness.light => FlexThemeData.light(
              useMaterial3: true,
              swapLegacyOnMaterial3: true,
              colorScheme: colorScheme,
            ),
          Brightness.dark => FlexThemeData.dark(
              useMaterial3: true,
              swapLegacyOnMaterial3: true,
              darkIsTrueBlack: prefsNotifier.trueDarkMode,
              colorScheme: colorScheme,
            )
        };

  final scheme = colorScheme;
  const buttonPadding =
      EdgeInsets.symmetric(horizontal: 20, vertical: 12);
  final buttonShape = RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(WanxRadius.pill),
  );

  return themeData
      .copyWith(
          // HIG Dynamic Type scale (typography.md) mapped onto
          // Material slots; see wanxTextTheme.
          textTheme: wanxTextTheme(
            scheme.onSurface,
            scheme.onSurfaceVariant,
          ),
          sliderTheme: const SliderThemeData(year2023: false),
          progressIndicatorTheme: ProgressIndicatorThemeData(
            year2023: false,
            color: scheme.primary,
            linearTrackColor: scheme.surfaceContainerHighest,
          ),
          scaffoldBackgroundColor: groupedBackgroundColor,
          appBarTheme: AppBarTheme(
            backgroundColor: groupedBackgroundColor,
            foregroundColor: scheme.onSurface,
            surfaceTintColor: Colors.transparent,
            elevation: 0,
            scrolledUnderElevation: 0,
            centerTitle: false,
            titleTextStyle: themeData.textTheme.titleLarge?.copyWith(
              color: scheme.onSurface,
              fontWeight: FontWeight.w700,
            ),
          ),
          cardTheme: CardThemeData(
            color: scheme.surfaceContainer,
            surfaceTintColor: Colors.transparent,
            elevation: 0,
            margin: EdgeInsets.zero,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(WanxRadius.lg),
              side: BorderSide(color: scheme.outlineVariant, width: 0.5),
            ),
          ),
          chipTheme: ChipThemeData(
            backgroundColor: scheme.surfaceContainer,
            selectedColor: scheme.primaryContainer,
            disabledColor: scheme.surfaceContainerHighest,
            labelStyle: TextStyle(color: scheme.onSurface),
            secondaryLabelStyle:
                TextStyle(color: scheme.onPrimaryContainer),
            side: BorderSide(color: scheme.outlineVariant),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(WanxRadius.pill),
            ),
            padding:
                const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          ),
          inputDecorationTheme: InputDecorationTheme(
            filled: true,
            // Content-layer fill (materials.md): a quiet tonal
            // field, never glass. Hint uses the secondary label,
            // verified >= 4.5:1 on this fill in both appearances.
            fillColor: scheme.surfaceContainerHighest,
            hintStyle: TextStyle(
              color: scheme.onSurfaceVariant,
              fontSize: WanxType.callout,
            ),
            prefixIconColor: scheme.onSurfaceVariant,
            suffixIconColor: scheme.onSurfaceVariant,
            contentPadding: const EdgeInsets.symmetric(
                horizontal: WanxSpace.lg, vertical: 14),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(WanxRadius.control),
              borderSide: BorderSide.none,
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(WanxRadius.control),
              borderSide: BorderSide.none,
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(WanxRadius.control),
              borderSide: BorderSide(color: scheme.primary, width: 1.5),
            ),
            errorBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(WanxRadius.control),
              borderSide: BorderSide(color: scheme.error),
            ),
          ),
          listTileTheme: ListTileThemeData(
            minTileHeight: 52,
            iconColor: scheme.onSurfaceVariant,
            titleTextStyle: themeData.textTheme.bodyLarge
                ?.copyWith(color: scheme.onSurface),
            subtitleTextStyle: themeData.textTheme.bodySmall
                ?.copyWith(color: scheme.onSurfaceVariant),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(WanxRadius.md),
            ),
          ),
          tabBarTheme: TabBarThemeData(
            labelColor: scheme.primary,
            unselectedLabelColor: scheme.onSurfaceVariant,
            indicatorColor: scheme.primary,
            indicatorSize: TabBarIndicatorSize.label,
            dividerColor: scheme.outlineVariant,
            labelStyle: const TextStyle(
                fontSize: WanxType.subhead, fontWeight: FontWeight.w600),
            unselectedLabelStyle:
                const TextStyle(fontSize: WanxType.subhead),
          ),
          filledButtonTheme: FilledButtonThemeData(
            style: FilledButton.styleFrom(
              minimumSize: const Size(0, kWanxMinTouchTarget),
              padding: buttonPadding,
              shape: buttonShape,
              textStyle: const TextStyle(
                  fontSize: WanxType.subhead, fontWeight: FontWeight.w600),
            ),
          ),
          outlinedButtonTheme: OutlinedButtonThemeData(
            style: OutlinedButton.styleFrom(
              minimumSize: const Size(0, kWanxMinTouchTarget),
              padding: buttonPadding,
              shape: buttonShape,
              side: BorderSide(color: scheme.outline),
              textStyle: const TextStyle(
                  fontSize: WanxType.subhead, fontWeight: FontWeight.w600),
            ),
          ),
          textButtonTheme: TextButtonThemeData(
            style: TextButton.styleFrom(
              minimumSize: const Size(0, kWanxMinTouchTarget),
              padding: buttonPadding,
              shape: buttonShape,
            ),
          ),
          iconButtonTheme: IconButtonThemeData(
            style: IconButton.styleFrom(
              minimumSize:
                  const Size(kWanxMinTouchTarget, kWanxMinTouchTarget),
              foregroundColor: scheme.onSurfaceVariant,
            ),
          ),
          switchTheme: SwitchThemeData(
            thumbColor: WidgetStateProperty.resolveWith(
              (states) => states.contains(WidgetState.selected)
                  ? scheme.onPrimary
                  : scheme.outline,
            ),
            trackColor: WidgetStateProperty.resolveWith(
              (states) => states.contains(WidgetState.selected)
                  ? scheme.primary
                  : scheme.surfaceContainerHighest,
            ),
          ),
          segmentedButtonTheme: SegmentedButtonThemeData(
            style: SegmentedButton.styleFrom(
              minimumSize: const Size(0, kWanxMinTouchTarget),
              backgroundColor: scheme.surfaceContainerHighest,
              foregroundColor: scheme.onSurfaceVariant,
              selectedBackgroundColor: scheme.surfaceContainer,
              selectedForegroundColor: scheme.onSurface,
              side: BorderSide.none,
              textStyle: const TextStyle(
                fontSize: WanxType.subhead,
                fontWeight: FontWeight.w600,
              ),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(WanxRadius.control),
              ),
            ),
          ),
          dividerTheme: DividerThemeData(
            color: scheme.outlineVariant,
            thickness: 0.5,
            space: 0,
          ),
          bottomSheetTheme: BottomSheetThemeData(
            backgroundColor: scheme.surfaceContainerLow,
            surfaceTintColor: Colors.transparent,
            showDragHandle: true,
            shape: const RoundedRectangleBorder(
              borderRadius: BorderRadius.vertical(
                  top: Radius.circular(WanxRadius.sheet)),
            ),
          ),
          drawerTheme:
              DrawerThemeData(backgroundColor: groupedBackgroundColor),
          dialogTheme: DialogThemeData(
            backgroundColor: scheme.surfaceContainerLow,
            surfaceTintColor: Colors.transparent,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(WanxRadius.xl),
            ),
          ),
          snackBarTheme: SnackBarThemeData(
            behavior: SnackBarBehavior.floating,
            backgroundColor: scheme.inverseSurface,
            contentTextStyle: TextStyle(color: scheme.onInverseSurface),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(WanxRadius.md),
            ),
          ),
          popupMenuTheme: PopupMenuThemeData(
            color: scheme.surfaceContainer,
            surfaceTintColor: Colors.transparent,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(WanxRadius.md),
            ),
          ),
          navigationBarTheme: NavigationBarThemeData(
            backgroundColor: scheme.surfaceContainer,
            indicatorColor: scheme.primaryContainer,
            labelTextStyle: WidgetStateProperty.resolveWith(
              (states) => TextStyle(
                fontSize: WanxType.caption2,
                fontWeight: states.contains(WidgetState.selected)
                    ? FontWeight.w600
                    : FontWeight.w400,
                color: states.contains(WidgetState.selected)
                    ? scheme.onSurface
                    : scheme.onSurfaceVariant,
              ),
            ),
          ),
          bottomNavigationBarTheme: BottomNavigationBarThemeData(
            selectedItemColor: scheme.primary,
            unselectedItemColor: scheme.onSurfaceVariant,
            selectedLabelStyle: const TextStyle(
                fontSize: WanxType.caption2, fontWeight: FontWeight.w600),
            unselectedLabelStyle:
                const TextStyle(fontSize: WanxType.caption2),
            showUnselectedLabels: true,
          ),
          navigationRailTheme: NavigationRailThemeData(
            indicatorColor: scheme.primaryContainer,
            selectedIconTheme: IconThemeData(color: scheme.primary),
            unselectedIconTheme:
                IconThemeData(color: scheme.onSurfaceVariant),
          ),
          // #986: strip Material motion on e-ink to avoid ghosting / extra refreshes
          splashFactory: isEinkMode ? NoSplash.splashFactory : null,
          highlightColor: isEinkMode ? Colors.transparent : null,
          pageTransitionsTheme: isEinkMode
              ? PageTransitionsTheme(
                  builders: {
                    for (final platform in TargetPlatform.values)
                      platform: const _NoAnimationPageTransitionsBuilder(),
                  },
                )
              : themeData.pageTransitionsTheme,
        )
      .useSystemChineseFont(brightness);
}

class _NoAnimationPageTransitionsBuilder extends PageTransitionsBuilder {
  const _NoAnimationPageTransitionsBuilder();

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    return child;
  }
}
