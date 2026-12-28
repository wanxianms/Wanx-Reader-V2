import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/widgets/common/container/filled_container.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:flutter/material.dart';

class HintBanner extends StatefulWidget {
  const HintBanner({
    super.key,
    required this.child,
    this.icon,
    this.hintKey,
    this.onClose,
    this.margin,
    this.padding,
  });

  final Widget child;
  final Widget? icon;
  final HintKey? hintKey;
  final VoidCallback? onClose;
  final EdgeInsetsGeometry? margin;
  final EdgeInsetsGeometry? padding;

  @override
  State<HintBanner> createState() => _HintBannerState();
}

class _HintBannerState extends State<HintBanner>
    with SingleTickerProviderStateMixin {
  late bool _visible;

  @override
  void initState() {
    super.initState();
    _visible =
        widget.hintKey == null ? true : Prefs().shouldShowHint(widget.hintKey!);
  }

  void _handleClose() {
    if (!_visible) return;

    widget.onClose?.call();

    if (widget.hintKey != null) {
      Prefs().setShowHint(widget.hintKey!, false);
    }

    AnxToast.show(L10n.of(context).hintBannerRestoreToast);

    setState(() {
      _visible = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final borderColor = WanxTone.info.foreground(colorScheme);
    final backgroundColor = WanxTone.info.background(colorScheme);

    return AnimatedSize(
      duration: const Duration(milliseconds: 250),
      curve: Curves.easeInOut,
      alignment: Alignment.topCenter,
      child: _visible
          ? FilledContainer(
              margin: widget.margin,
              color: backgroundColor,
              child: Stack(
                children: [
                  Padding(
                    padding: const EdgeInsets.only(
                        left: WanxSpace.md,
                        top: WanxSpace.md,
                        right: kWanxMinTouchTarget,
                        bottom: WanxSpace.md),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        if (widget.icon != null) ...[
                          IconTheme(
                            data: IconTheme.of(context)
                                .copyWith(color: borderColor),
                            child: widget.icon!,
                          ),
                          const SizedBox(width: WanxSpace.md),
                        ],
                        Expanded(child: widget.child),
                      ],
                    ),
                  ),
                  Positioned(
                    right: 0,
                    top: 0,
                    child: IconButton(
                      onPressed: _handleClose,
                      icon: Icon(
                        Icons.close,
                        size: WanxIconSize.sm,
                        color: borderColor,
                      ),
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints.tightFor(
                          width: kWanxMinTouchTarget,
                          height: kWanxMinTouchTarget),
                      splashRadius: WanxSpace.xl,
                      tooltip: L10n.of(context).close,
                    ),
                  ),
                ],
              ),
            )
          : const SizedBox.shrink(),
    );
  }
}
