import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:flutter/material.dart';

class IconAndText extends StatelessWidget {
  final Widget icon;
  final String text;
  final VoidCallback? onTap;
  final double? fontSize;
  final bool compact;

  const IconAndText({
    super.key,
    required this.icon,
    required this.text,
    this.onTap,
    this.fontSize,
    this.compact = false,
  });

  @override
  Widget build(BuildContext context) {
    // Hit region never drops below 48dp, even in compact toolbars.
    final double width = compact
        ? kWanxMinTouchTarget
        : kWanxMinTouchTarget + WanxSpace.sm;
    final double minHeight = compact
        ? kWanxMinTouchTarget + WanxSpace.sm
        : kWanxMinTouchTarget + WanxSpace.lg;

    if (!Prefs().showActionLabels) {
      if (onTap == null) {
        return SizedBox(
          width: width,
          height: minHeight,
          child: Center(child: icon),
        );
      }

      return IconButton(
        onPressed: onTap,
        padding: const EdgeInsets.all(WanxSpace.sm),
        constraints: const BoxConstraints(
          minWidth: kWanxMinTouchTarget,
          minHeight: kWanxMinTouchTarget,
        ),
        icon: icon,
        tooltip: text,
      );
    }

    // Caller-supplied size is floored at Caption 2 (11pt); the label
    // wraps/ellipsizes instead of being scaled down by FittedBox, so
    // large textScaler settings stay legible.
    final effectiveFontSize = fontSize == null
        ? WanxType.caption2
        : fontSize!.clamp(WanxType.caption2, double.infinity).toDouble();
    Widget content = ConstrainedBox(
      constraints: BoxConstraints(minWidth: width, minHeight: minHeight),
      child: Padding(
        padding: const EdgeInsets.symmetric(
            horizontal: WanxSpace.xs, vertical: WanxSpace.xs),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            icon,
            SizedBox(height: compact ? WanxSpace.xs : WanxSpace.sm),
            ConstrainedBox(
              constraints: BoxConstraints(
                  maxWidth: compact
                      ? kWanxMinTouchTarget + WanxSpace.xl
                      : kWanxMinTouchTarget * 2),
              child: Text(
                text,
                style: TextStyle(
                  fontSize: effectiveFontSize,
                  height: WanxType.leadingCaption,
                ),
                textAlign: TextAlign.center,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
      ),
    );

    if (onTap == null) {
      return content;
    }

    return Semantics(
      button: true,
      label: text,
      child: Material(
        color: Theme.of(context).colorScheme.surface.withAlpha(0),
        borderRadius: BorderRadius.circular(WanxRadius.sm),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(WanxRadius.sm),
          child: content,
        ),
      ),
    );
  }
}
