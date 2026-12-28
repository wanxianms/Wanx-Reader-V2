import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:flutter/material.dart';

/// Defines a single dropdown item used by [AnxDropdownButton].
class DropdownItem<T> {
  const DropdownItem({
    required this.value,
    required this.label,
    this.icon,
  });

  final T value;
  final String label;
  final Widget? icon;
}

/// A thin wrapper around [DropdownButton] that provides consistent styling
/// and accepts [DropdownItem] definitions across the app.
class AnxDropdownButton<T> extends StatelessWidget {
  const AnxDropdownButton({
    super.key,
    required this.items,
    required this.value,
    required this.onChanged,
    this.isExpanded = true,
    this.hint,
    this.decoration,
    this.textStyle,
    this.enabled = true,
    this.semanticLabel,
  });

  final List<DropdownItem<T>> items;
  final T value;
  final ValueChanged<T?>? onChanged;
  final bool isExpanded;
  final Widget? hint;
  final BoxDecoration? decoration;
  final TextStyle? textStyle;
  final bool enabled;
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: semanticLabel,
      child: ConstrainedBox(
        constraints:
            const BoxConstraints(minHeight: kWanxMinTouchTarget),
        child: DropdownButton<T>(
      isDense: false,
      itemHeight: kWanxMinTouchTarget,
      value: value,
      isExpanded: isExpanded,
      underline: const SizedBox.shrink(),
      hint: hint,
      items: items.map((item) {
        return DropdownMenuItem<T>(
          value: item.value,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (item.icon != null) ...[
                item.icon!,
                const SizedBox(width: WanxSpace.sm),
              ],
              Flexible(
                child: Text(
                  item.label,
                  style: textStyle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        );
      }).toList(),
      onChanged: enabled ? onChanged : null,
        ),
      ),
    );
  }
}
