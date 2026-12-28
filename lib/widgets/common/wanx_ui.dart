// Wanx unified design language (V2 UI refactor, HIG-calibrated).
//
// One token set + a small component kit shared by the bookshelf, the
// four book-source tabs, book detail, the download center / task
// detail, import entry points and the reader error state. Everything
// derives from the ambient [ColorScheme] so light, dark, true-black
// and e-ink themes stay consistent, and status is never conveyed by
// colour alone (icon + text label everywhere).
//
// Values follow Apple's Human Interface Guidelines via the
// apple-design skill references: type scale from
// typography.md (Dynamic Type, Large default), contrast floors from
// accessibility.md (4.5:1 up to 17pt), 44pt hit regions from
// buttons.md (kept at 48dp here, the Material floor), semantic
// colours from color.md / dark-mode.md, Liquid Glass only on the
// floating functional layer (materials.md). Spacing / radii scales
// are the skill's suggestions (Apple publishes no spacing scale).
import 'package:flutter/material.dart';

/// Spacing scale (4pt grid; skill suggestion).
abstract final class WanxSpace {
  static const double xs = 4;
  static const double sm = 8;
  static const double md = 12;
  static const double lg = 16;
  static const double xl20 = 20;
  static const double xl = 24;
  static const double xxl = 32;

  /// Page gutter used by every refactored screen (16-20pt range).
  static const double page = 16;
}

/// Corner radii scale (skill suggestion: 10 / 14 / 22 + pill;
/// existing card radius kept at 16 for concentric nesting with the
/// 16pt page gutter).
abstract final class WanxRadius {
  static const double sm = 8;

  /// Controls: search fields, segmented tracks, small buttons.
  static const double control = 10;
  static const double md = 12;
  static const double lg = 16;
  static const double xl = 20;

  /// Floating functional layer (tab bar glass capsule).
  static const double glass = 32;
  static const double sheet = 28;
  static const double pill = 999;
}

/// HIG type scale (typography.md, Dynamic Type Large default).
/// Sizes in pt = logical px at default text scaling; layouts must
/// still survive large textScaler values, so never pair these with
/// fixed-height text containers.
abstract final class WanxType {
  static const double largeTitle = 34;
  static const double title1 = 28;
  static const double title2 = 22;
  static const double title3 = 20;
  static const double headline = 17;
  static const double body = 17;
  static const double callout = 16;
  static const double subhead = 15;
  static const double footnote = 13;
  static const double caption1 = 12;

  /// Smallest permitted text size on mobile (accessibility.md).
  static const double caption2 = 11;

  /// Line-height multipliers (leading / size) from the same table.
  static const double leadingLargeTitle = 41 / 34;
  static const double leadingTitle1 = 34 / 28;
  static const double leadingTitle2 = 28 / 22;
  static const double leadingTitle3 = 25 / 20;
  static const double leadingBody = 22 / 17;
  static const double leadingCallout = 21 / 16;
  static const double leadingSubhead = 20 / 15;
  static const double leadingFootnote = 18 / 13;
  static const double leadingCaption = 16 / 12;
}

/// Semantic colours with light/dark variants (color.md: never
/// hard-code a single-appearance value). Secondary-label and
/// placeholder values are solid equivalents of the skill's computed
/// alpha tokens, verified >= 4.5:1 on grouped and cell backgrounds
/// in both appearances (see test/widgets/wanx_ui_test.dart).
abstract final class WanxSemantic {
  // Labels
  static const Color labelLight = Color(0xFF000000);
  static const Color labelDark = Color(0xFFFFFFFF);

  /// Secondary text: 6.23:1 on #F2F2F7, 6.96:1 on white (light);
  /// 7.69:1 on #1C1C1E, 6.30:1 on #2C2C2E (dark).
  static const Color secondaryLabelLight = Color(0xFF59595F);
  static const Color secondaryLabelDark = Color(0xFFAEAEB2);

  /// Accent as text (links, selected tab label): 5.17:1 on grouped
  /// light background, 6.11:1 on dark grouped background.
  static const Color accentTextLight = Color(0xFF0062CE);
  static const Color accentTextDark = Color(0xFF3F9EFF);

  /// Accent as a filled prominent-button background; white text on
  /// it is 4.59:1 (the plain system blue only reaches ~4.0:1).
  static const Color accentFillLight = Color(0xFF0071EC);
  static const Color accentFillDark = Color(0xFF0974DF);

  /// Destructive fill; white text on it is 4.55:1.
  static const Color destructiveFillLight = Color(0xFFDE332A);
  static const Color destructiveFillDark = Color(0xFFD83B31);

  // Grouped backgrounds (systemGroupedBackground equivalents).
  static const Color groupedBackgroundLight = Color(0xFFF2F2F7);
  static const Color groupedBackgroundDark = Color(0xFF1C1C1E);
  static const Color cellBackgroundLight = Color(0xFFFFFFFF);
  static const Color cellBackgroundDark = Color(0xFF2C2C2E);

  /// Liquid Glass functional-layer fill (skill suggestion):
  /// translucent so content peeks through, opaque enough that
  /// monochrome labels stay legible over scrolling covers.
  static const Color glassFillLight = Color(0x8CFFFFFF); // white 55%
  static const Color glassFillDark = Color(0x8C1E1E20); // #1E1E20 55%
  static const Color glassBorderLight = Color(0x99FFFFFF); // white 60%
  static const Color glassBorderDark = Color(0x1FFFFFFF); // white 12%
  static const Color glassHighlightLight = Color(0xB3FFFFFF); // white 70%
  static const Color glassHighlightDark = Color(0x1FFFFFFF); // white 12%

  static Color secondaryLabel(Brightness b) =>
      b == Brightness.dark ? secondaryLabelDark : secondaryLabelLight;
  static Color accentText(Brightness b) =>
      b == Brightness.dark ? accentTextDark : accentTextLight;
  static Color glassFill(Brightness b) =>
      b == Brightness.dark ? glassFillDark : glassFillLight;
  static Color glassBorder(Brightness b) =>
      b == Brightness.dark ? glassBorderDark : glassBorderLight;
  static Color glassHighlight(Brightness b) =>
      b == Brightness.dark ? glassHighlightDark : glassHighlightLight;
}

/// Builds the app [TextTheme] on the HIG scale, mapping Material
/// slots to Dynamic Type styles: display = Large Title / Title 1 /
/// Title 2, headline = Title 2 / Title 3 / Headline, title = Title 3
/// / Headline / Subhead, body = Body / Callout / Footnote,
/// label = Subhead / Caption 1 / Caption 2.
TextTheme wanxTextTheme(Color label, Color secondaryLabel) {
  TextStyle style(double size, double leading, FontWeight weight,
          [Color? color]) =>
      TextStyle(
        fontSize: size,
        height: leading,
        fontWeight: weight,
        color: color ?? label,
      );
  return TextTheme(
    displayLarge:
        style(WanxType.largeTitle, WanxType.leadingLargeTitle, FontWeight.w400),
    displayMedium:
        style(WanxType.title1, WanxType.leadingTitle1, FontWeight.w400),
    displaySmall:
        style(WanxType.title2, WanxType.leadingTitle2, FontWeight.w400),
    headlineLarge:
        style(WanxType.title2, WanxType.leadingTitle2, FontWeight.w700),
    headlineMedium:
        style(WanxType.title3, WanxType.leadingTitle3, FontWeight.w600),
    headlineSmall:
        style(WanxType.headline, WanxType.leadingBody, FontWeight.w600),
    titleLarge:
        style(WanxType.title3, WanxType.leadingTitle3, FontWeight.w600),
    titleMedium:
        style(WanxType.headline, WanxType.leadingBody, FontWeight.w600),
    titleSmall:
        style(WanxType.subhead, WanxType.leadingSubhead, FontWeight.w600),
    bodyLarge: style(WanxType.body, WanxType.leadingBody, FontWeight.w400),
    bodyMedium:
        style(WanxType.callout, WanxType.leadingCallout, FontWeight.w400),
    bodySmall: style(WanxType.footnote, WanxType.leadingFootnote,
        FontWeight.w400, secondaryLabel),
    labelLarge:
        style(WanxType.subhead, WanxType.leadingSubhead, FontWeight.w600),
    labelMedium: style(WanxType.caption1, WanxType.leadingCaption,
        FontWeight.w500, secondaryLabel),
    labelSmall: style(WanxType.caption2, 13 / 11, FontWeight.w500,
        secondaryLabel),
  );
}

/// Minimum touch target (Material / WCAG). Icon-only actions in the
/// refactored screens never go below this.
const double kWanxMinTouchTarget = 48;

/// Icon size scale (icons.md: match symbol weight/size to adjacent
/// text; 24 is the standard toolbar/tab glyph, smaller sizes only
/// for inline meta, larger for empty-state illustration glyphs).
abstract final class WanxIconSize {
  static const double xs = 16;
  static const double sm = 18;
  static const double md = 20;
  static const double standard = 24;
  static const double lg = 28;
  static const double xl = 32;
  static const double illustration = 48;
}

/// Semantic tone for status chips / banners. Maps to scheme colours
/// in both brightnesses; always paired with an icon and a label.
enum WanxTone { neutral, primary, success, warning, danger, info }

extension WanxToneColors on WanxTone {
  Color foreground(ColorScheme scheme) => switch (this) {
        WanxTone.neutral => scheme.onSurfaceVariant,
        WanxTone.primary => scheme.onPrimaryContainer,
        WanxTone.success => scheme.brightness == Brightness.dark
            ? const Color(0xFF8FD6A4)
            : const Color(0xFF146C2E),
        WanxTone.warning => scheme.brightness == Brightness.dark
            ? const Color(0xFFF2C879)
            : const Color(0xFF7A4D00),
        WanxTone.danger => scheme.onErrorContainer,
        WanxTone.info => scheme.onSecondaryContainer,
      };

  Color background(ColorScheme scheme) => switch (this) {
        WanxTone.neutral => scheme.surfaceContainerHighest,
        WanxTone.primary => scheme.primaryContainer,
        WanxTone.success => scheme.brightness == Brightness.dark
            ? const Color(0xFF173D24)
            : const Color(0xFFD9F0DE),
        WanxTone.warning => scheme.brightness == Brightness.dark
            ? const Color(0xFF453311)
            : const Color(0xFFFBEBC8),
        WanxTone.danger => scheme.errorContainer,
        WanxTone.info => scheme.secondaryContainer,
      };
}

/// Small status pill: icon + label, readable in dark mode and for
/// colour-blind users (never colour-only).
class WanxStatusChip extends StatelessWidget {
  const WanxStatusChip({
    super.key,
    required this.label,
    this.icon,
    this.tone = WanxTone.neutral,
  });

  final String label;
  final IconData? icon;
  final WanxTone tone;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final fg = tone.foreground(scheme);
    return Semantics(
      label: label,
      child: ExcludeSemantics(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: WanxSpace.sm, vertical: WanxSpace.xs),
          decoration: BoxDecoration(
            color: tone.background(scheme),
            borderRadius: BorderRadius.circular(WanxRadius.pill),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (icon != null) ...[
                Icon(icon, size: WanxIconSize.xs, color: fg),
                const SizedBox(width: 4),
              ],
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: fg,
                        fontWeight: FontWeight.w600,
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

/// Book cover with a designed placeholder. Falls back primary ->
/// fallback URL -> placeholder (title initial on a tonal surface, so
/// dark mode never gets a glaring white box). Decorative for screen
/// readers by default: the surrounding tile announces the book.
class WanxCover extends StatelessWidget {
  const WanxCover({
    super.key,
    required this.title,
    this.imageUrl = '',
    this.fallbackUrl = '',
    this.width = 52,
    this.height = 72,
    this.semanticLabel,
  });

  final String title;
  final String imageUrl;
  final String fallbackUrl;
  final double width;
  final double height;

  /// When null the cover is excluded from semantics (the parent tile
  /// already names the book). Pass a label for standalone covers.
  final String? semanticLabel;

  Widget _placeholder(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final initial = title.trim().isEmpty
        ? '书'
        : String.fromCharCode(title.trim().runes.first);
    return Container(
      width: width,
      height: height,
      color: scheme.surfaceContainerHighest,
      alignment: Alignment.center,
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(Icons.menu_book_outlined,
              size: height * 0.32, color: scheme.onSurfaceVariant),
          const SizedBox(height: 2),
          Text(
            initial,
            maxLines: 1,
            style: TextStyle(
              fontSize: height * 0.2,
              fontWeight: FontWeight.w700,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final primary = imageUrl.trim();
    final fallback = fallbackUrl.trim();
    Widget child;
    if (primary.isEmpty && fallback.isEmpty) {
      child = _placeholder(context);
    } else {
      final url = primary.isNotEmpty ? primary : fallback;
      child = Image.network(
        url,
        width: width,
        height: height,
        fit: BoxFit.cover,
        // Covers come from arbitrary source hosts; never let a slow
        // host block the list, and never show a broken-image glyph.
        loadingBuilder: (context, image, progress) =>
            progress == null ? image : _placeholder(context),
        errorBuilder: (context, _, __) {
          if (fallback.isNotEmpty && fallback != url) {
            return Image.network(
              fallback,
              width: width,
              height: height,
              fit: BoxFit.cover,
              errorBuilder: (context, ___, ____) => _placeholder(context),
            );
          }
          return _placeholder(context);
        },
      );
    }
    final cover = ClipRRect(
      borderRadius: BorderRadius.circular(WanxRadius.sm),
      child: SizedBox(width: width, height: height, child: child),
    );
    if (semanticLabel == null) return ExcludeSemantics(child: cover);
    return Semantics(image: true, label: semanticLabel, child: cover);
  }
}

/// Unified empty / error / offline / loading state. Announced as a
/// live region so screen-reader users hear state changes, with an
/// optional primary + secondary action (each >= 48dp).
class WanxStateView extends StatelessWidget {
  const WanxStateView({
    super.key,
    required this.icon,
    required this.title,
    this.message,
    this.tone = WanxTone.neutral,
    this.primaryLabel,
    this.onPrimary,
    this.secondaryLabel,
    this.onSecondary,
    this.compact = false,
  });

  final IconData icon;
  final String title;
  final String? message;
  final WanxTone tone;
  final String? primaryLabel;
  final VoidCallback? onPrimary;
  final String? secondaryLabel;
  final VoidCallback? onSecondary;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Semantics(
      liveRegion: true,
      container: true,
      child: Center(
        child: SingleChildScrollView(
          padding: EdgeInsets.all(compact ? WanxSpace.lg : WanxSpace.xl),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: compact ? 56 : 72,
                height: compact ? 56 : 72,
                decoration: BoxDecoration(
                  color: tone.background(scheme),
                  shape: BoxShape.circle,
                ),
                child: Icon(icon,
                    size: compact ? 28 : 36, color: tone.foreground(scheme)),
              ),
              const SizedBox(height: WanxSpace.lg),
              Text(
                title,
                textAlign: TextAlign.center,
                style: theme.textTheme.titleMedium
                    ?.copyWith(fontWeight: FontWeight.w700),
              ),
              if (message != null && message!.isNotEmpty) ...[
                const SizedBox(height: WanxSpace.sm),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 420),
                  child: Text(
                    message!,
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodyMedium
                        ?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                ),
              ],
              if (primaryLabel != null || secondaryLabel != null) ...[
                const SizedBox(height: WanxSpace.xl),
                Wrap(
                  spacing: WanxSpace.md,
                  runSpacing: WanxSpace.sm,
                  alignment: WrapAlignment.center,
                  children: [
                    if (secondaryLabel != null)
                      OutlinedButton(
                        onPressed: onSecondary,
                        child: Text(secondaryLabel!),
                      ),
                    if (primaryLabel != null)
                      FilledButton(
                        onPressed: onPrimary,
                        child: Text(primaryLabel!),
                      ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Section heading with optional trailing count / action.
class WanxSectionHeader extends StatelessWidget {
  const WanxSectionHeader({
    super.key,
    required this.title,
    this.count,
    this.trailing,
  });

  final String title;
  final int? count;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Semantics(
      header: true,
      label: count == null ? title : '$title，共 $count 项',
      child: ExcludeSemantics(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
              WanxSpace.page, WanxSpace.lg, WanxSpace.page, WanxSpace.sm),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w700,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
              if (count != null)
                Text('$count',
                    style: theme.textTheme.labelMedium?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant)),
              if (trailing != null) trailing!,
            ],
          ),
        ),
      ),
    );
  }
}

/// Icon + text meta line (author / source / updated time ...).
class WanxMetaLine extends StatelessWidget {
  const WanxMetaLine({super.key, required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: WanxIconSize.xs, color: theme.colorScheme.onSurfaceVariant),
        const SizedBox(width: 4),
        Flexible(
          child: Text(
            text,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall
                ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
          ),
        ),
      ],
    );
  }
}

/// Progress bar with a spoken percentage (screen readers otherwise
/// get nothing from a bare [LinearProgressIndicator]).
class WanxProgressBar extends StatelessWidget {
  const WanxProgressBar({
    super.key,
    required this.value,
    required this.semanticLabel,
    this.tone = WanxTone.primary,
  });

  /// 0..1, or null for indeterminate.
  final double? value;
  final String semanticLabel;
  final WanxTone tone;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final clamped = value?.clamp(0.0, 1.0);
    final percent =
        clamped == null ? null : '${(clamped * 100).round()}%';
    return Semantics(
      label: semanticLabel,
      value: percent,
      child: ExcludeSemantics(
        child: ClipRRect(
          borderRadius: BorderRadius.circular(WanxRadius.pill),
          child: LinearProgressIndicator(
            value: clamped,
            minHeight: 6,
            backgroundColor: scheme.surfaceContainerHighest,
            color: tone == WanxTone.danger
                ? scheme.error
                : tone == WanxTone.success
                    ? tone.foreground(scheme)
                    : scheme.primary,
          ),
        ),
      ),
    );
  }
}

/// One filter option for [WanxFilterBar].
class WanxFilterOption<T> {
  const WanxFilterOption({
    required this.value,
    required this.label,
    this.count,
    this.icon,
  });

  final T value;
  final String label;
  final int? count;
  final IconData? icon;
}

/// Horizontally scrollable single-select filter chips with counts.
/// Selection is announced (selected state + count in the label).
class WanxFilterBar<T> extends StatelessWidget {
  const WanxFilterBar({
    super.key,
    required this.options,
    required this.selected,
    required this.onSelected,
    this.semanticLabel = '筛选',
  });

  final List<WanxFilterOption<T>> options;
  final T selected;
  final ValueChanged<T> onSelected;
  final String semanticLabel;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      container: true,
      label: semanticLabel,
      child: SizedBox(
        height: kWanxMinTouchTarget,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: WanxSpace.page),
          itemCount: options.length,
          separatorBuilder: (_, __) => const SizedBox(width: WanxSpace.sm),
          itemBuilder: (context, i) {
            final option = options[i];
            final isSelected = option.value == selected;
            final label = option.count == null
                ? option.label
                : '${option.label} ${option.count}';
            return Center(
              child: Semantics(
                button: true,
                selected: isSelected,
                label: option.count == null
                    ? option.label
                    : '${option.label}，共 ${option.count} 项',
                child: ExcludeSemantics(
                  child: FilterChip(
                    avatar: option.icon == null
                        ? null
                        : Icon(option.icon, size: WanxIconSize.xs),
                    label: Text(label),
                    selected: isSelected,
                    showCheckmark: false,
                    onSelected: (_) => onSelected(option.value),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

/// Unified search field: filled tonal surface, clear button with a
/// spoken label, search action on submit.
class WanxSearchField extends StatelessWidget {
  const WanxSearchField({
    super.key,
    required this.controller,
    required this.hintText,
    this.onSubmitted,
    this.onChanged,
    this.semanticLabel,
    this.autofocus = false,
  });

  final TextEditingController controller;
  final String hintText;
  final ValueChanged<String>? onSubmitted;
  final ValueChanged<String>? onChanged;
  final String? semanticLabel;
  final bool autofocus;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      textField: true,
      label: semanticLabel ?? hintText,
      child: ValueListenableBuilder<TextEditingValue>(
        valueListenable: controller,
        builder: (context, value, _) {
          return TextField(
            controller: controller,
            autofocus: autofocus,
            textInputAction: TextInputAction.search,
            onSubmitted: onSubmitted,
            onChanged: onChanged,
            decoration: InputDecoration(
              hintText: hintText,
              prefixIcon: const Icon(Icons.search),
              suffixIcon: value.text.isEmpty
                  ? (onSubmitted == null
                      ? null
                      : IconButton(
                          icon: const Icon(Icons.arrow_forward),
                          tooltip: '搜索',
                          onPressed: () => onSubmitted!(controller.text),
                        ))
                  : IconButton(
                      icon: const Icon(Icons.clear),
                      tooltip: '清空输入',
                      onPressed: () {
                        controller.clear();
                        onChanged?.call('');
                      },
                    ),
            ),
          );
        },
      ),
    );
  }
}

/// Inline notice / error banner (icon + text + optional action).
class WanxBanner extends StatelessWidget {
  const WanxBanner({
    super.key,
    required this.icon,
    required this.message,
    this.tone = WanxTone.info,
    this.actionLabel,
    this.onAction,
  });

  final IconData icon;
  final String message;
  final WanxTone tone;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final fg = tone.foreground(scheme);
    return Semantics(
      liveRegion: tone == WanxTone.danger,
      container: true,
      child: Container(
        margin: const EdgeInsets.fromLTRB(
            WanxSpace.page, WanxSpace.sm, WanxSpace.page, WanxSpace.sm),
        padding: const EdgeInsets.symmetric(
            horizontal: WanxSpace.md, vertical: WanxSpace.sm),
        decoration: BoxDecoration(
          color: tone.background(scheme),
          borderRadius: BorderRadius.circular(WanxRadius.md),
        ),
        child: Row(
          children: [
            Icon(icon, size: WanxIconSize.sm, color: fg),
            const SizedBox(width: WanxSpace.sm),
            Expanded(
              child: Text(
                message,
                style: Theme.of(context)
                    .textTheme
                    .bodySmall
                    ?.copyWith(color: fg),
              ),
            ),
            if (actionLabel != null)
              TextButton(onPressed: onAction, child: Text(actionLabel!)),
          ],
        ),
      ),
    );
  }
}

/// `2026-12-26 13:04` style absolute time.
String wanxFormatDateTime(DateTime time) {
  String two(int v) => v.toString().padLeft(2, '0');
  return '${time.year}-${two(time.month)}-${two(time.day)} '
      '${two(time.hour)}:${two(time.minute)}';
}

/// Human relative time: 刚刚 / N 分钟前 / N 小时前 / N 天前 / date.
String wanxRelativeTime(DateTime time, {DateTime? now}) {
  final diff = (now ?? DateTime.now()).difference(time);
  if (diff.isNegative || diff.inMinutes < 1) return '刚刚';
  if (diff.inMinutes < 60) return '${diff.inMinutes} 分钟前';
  if (diff.inHours < 24) return '${diff.inHours} 小时前';
  if (diff.inDays < 30) return '${diff.inDays} 天前';
  return wanxFormatDateTime(time).substring(0, 10);
}

/// Relative time from an epoch value that may be seconds or
/// milliseconds (Legado sources use both). Null when unset/invalid.
String? wanxRelativeEpoch(int epoch) {
  if (epoch <= 0) return null;
  final ms = epoch < 100000000000 ? epoch * 1000 : epoch;
  final time = DateTime.fromMillisecondsSinceEpoch(ms);
  if (time.year < 2000 || time.year > 2100) return null;
  return wanxRelativeTime(time);
}
