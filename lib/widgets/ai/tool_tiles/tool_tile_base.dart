import 'package:anx_reader/widgets/common/container/outlined_container.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:flutter/material.dart';

class ToolTileBase extends StatefulWidget {
  const ToolTileBase({
    super.key,
    required this.title,
    required this.leadingIcon,
    required this.tone,
    required this.statusLabel,
    this.initiallyExpanded = false,
    this.contentBuilder,
  });

  final String title;
  final IconData leadingIcon;
  final WanxTone tone;

  /// Spoken/visible status text; status is never colour alone.
  final String statusLabel;
  final bool initiallyExpanded;
  final WidgetBuilder? contentBuilder;

  bool get expandable => contentBuilder != null;

  static WanxTone toneFor(String status) {
    switch (status) {
      case 'success':
        return WanxTone.success;
      case 'failed':
        return WanxTone.danger;
      default:
        return WanxTone.warning;
    }
  }

  @override
  State<ToolTileBase> createState() => _ToolTileBaseState();
}

class _ToolTileBaseState extends State<ToolTileBase> {
  late bool _expanded;

  @override
  void initState() {
    super.initState();
    _expanded = widget.initiallyExpanded;
  }

  void _toggle() {
    if (!widget.expandable) {
      return;
    }
    setState(() {
      _expanded = !_expanded;
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return OutlinedContainer(
      padding: const EdgeInsets.symmetric(
          vertical: WanxSpace.sm, horizontal: WanxSpace.md),
      radius: WanxRadius.md,
      child: Semantics(
        button: widget.expandable,
        expanded: widget.expandable ? _expanded : null,
        label: '${widget.title}, ${widget.statusLabel}',
        child: InkWell(
          borderRadius: BorderRadius.circular(WanxRadius.md),
          onTap: widget.expandable ? _toggle : null,
          child: ConstrainedBox(
            constraints:
                const BoxConstraints(minHeight: kWanxMinTouchTarget),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Row(
                  children: [
                    Icon(widget.leadingIcon, size: WanxIconSize.xs),
                    const SizedBox(width: WanxSpace.sm),
                    Expanded(
                      child: Text(
                        widget.title,
                        style: theme.textTheme.titleSmall,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: WanxSpace.sm),
                    WanxStatusChip(
                      label: widget.statusLabel,
                      tone: widget.tone,
                    ),
                    if (widget.expandable)
                      Icon(
                        _expanded
                            ? Icons.expand_less
                            : Icons.expand_more,
                        size: WanxIconSize.md,
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                  ],
                ),
                if (widget.expandable && _expanded) ...[
                  const SizedBox(height: WanxSpace.sm),
                  widget.contentBuilder!(context),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
