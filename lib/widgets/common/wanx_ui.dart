// Wanx unified design language (V2 UI refactor).
//
// One token set + a small component kit shared by the bookshelf, the
// four book-source tabs, book detail, the download center / task
// detail, import entry points and the reader error state. Everything
// derives from the ambient [ColorScheme] so light, dark, true-black
// and e-ink themes stay consistent, and status is never conveyed by
// colour alone (icon + text label everywhere).
import 'package:flutter/material.dart';

/// Spacing scale (4pt grid).
abstract final class WanxSpace {
  static const double xs = 4;
  static const double sm = 8;
  static const double md = 12;
  static const double lg = 16;
  static const double xl = 24;
  static const double xxl = 32;

  /// Page gutter used by every refactored screen.
  static const double page = 16;
}

/// Corner radii scale.
abstract final class WanxRadius {
  static const double sm = 8;
  static const double md = 12;
  static const double lg = 16;
  static const double xl = 20;
  static const double sheet = 28;
  static const double pill = 999;
}

/// Minimum touch target (Material / WCAG). Icon-only actions in the
/// refactored screens never go below this.
const double kWanxMinTouchTarget = 48;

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
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(
            color: tone.background(scheme),
            borderRadius: BorderRadius.circular(WanxRadius.pill),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (icon != null) ...[
                Icon(icon, size: 14, color: fg),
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
        Icon(icon, size: 14, color: theme.colorScheme.onSurfaceVariant),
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
                        : Icon(option.icon, size: 16),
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
            Icon(icon, size: 18, color: fg),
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
