import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/widgets/common/color_picker_sheet.dart';
import 'package:anx_reader/widgets/delete_confirm.dart';
import 'package:flutter/material.dart';
import 'package:anx_reader/utils/color/hash_color.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';

class TagChip extends StatelessWidget {
  const TagChip({
    super.key,
    required this.label,
    this.color,
    this.selected = false,
    this.onTap,
    this.onLongPress,
    this.dense = false,
  });

  final String label;
  final Color? color;
  final bool selected;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final bool dense;

  Color _colorForLabel(String value) {
    return color ?? hashColor(value);
  }

  @override
  Widget build(BuildContext context) {
    ThemeData theme = Theme.of(context);
    final isEink = Prefs().eInkMode;

    final transparent = theme.colorScheme.surface.withAlpha(0);
    final einkBgColor = selected ? theme.colorScheme.secondary : transparent;
    final einkBorderColor =
        selected ? transparent : theme.colorScheme.onSurface;
    final einkForeground =
        selected ? theme.colorScheme.onSecondary : theme.colorScheme.onSurface;

    final baseColor = _colorForLabel(label);
    final normalBgColor = selected ? baseColor.withAlpha(46) : transparent;
    final normalBorderColor =
        selected ? transparent : baseColor.withAlpha(102);
    // Tag colour is user/hash data and can be arbitrarily light, so it
    // tints the chip but never carries the text: onSurface keeps the
    // label >= 4.5:1 in both appearances, selection is also announced.
    final normalForeground = theme.colorScheme.onSurface;

    final bgColor = isEink ? einkBgColor : normalBgColor;
    final borderColor = isEink ? einkBorderColor : normalBorderColor;
    final foreground = isEink ? einkForeground : normalForeground;
    final tappable = onTap != null || onLongPress != null;

    return Semantics(
      button: tappable,
      selected: selected,
      label: label,
      child: Material(
        color: transparent,
        borderRadius: BorderRadius.circular(WanxRadius.pill),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          borderRadius: BorderRadius.circular(WanxRadius.pill),
          onTap: onTap,
          onLongPress: onLongPress,
          onSecondaryTap: onLongPress,
          child: Container(
            constraints: tappable
                ? const BoxConstraints(minHeight: kWanxMinTouchTarget)
                : null,
            alignment: Alignment.center,
            padding: dense
                ? const EdgeInsets.symmetric(
                    horizontal: WanxSpace.sm, vertical: WanxSpace.xs)
                : const EdgeInsets.symmetric(
                    horizontal: WanxSpace.lg, vertical: WanxSpace.sm),
            decoration: BoxDecoration(
              color: bgColor,
              borderRadius: BorderRadius.circular(WanxRadius.pill),
              border: Border.all(color: borderColor, width: 1),
            ),
            child: Text(
              '# $label',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelLarge?.copyWith(
                fontWeight: FontWeight.w600,
                color: foreground,
              ),
            ),
          ),
        ),
      ),
    );
  }

  static Future<void> showEditDialog({
    required BuildContext context,
    required String initialName,
    required Color? initialColor, // RGB
    required Future<void> Function(String newName) onRename,
    required Future<void> Function(Color color) onColorChange,
    required Future<void> Function() onDelete,
  }) async {
    final l10n = L10n.of(context);
    final controller = TextEditingController(text: initialName);
    await showDialog(
      context: context,
      builder: (dialogContext) {
        Color colorValue =
            (initialColor ?? hashColor(initialName)).withAlpha(0xFF);
        return StatefulBuilder(
          builder: (context, setStateDialog) {
            return AlertDialog(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(WanxRadius.xl),
              ),
              title: Row(
                children: [
                  Expanded(child: Text(l10n.tagEditTitle)),
                  DeleteConfirm(delete: () async {
                    await onDelete();
                    if (context.mounted) Navigator.of(dialogContext).pop();
                  }),
                ],
              ),
              content: TextField(
                controller: controller,
                decoration: InputDecoration(
                  labelText: l10n.tagEditTitle,
                  hintText: l10n.tagNamePlaceholder,
                ),
                textInputAction: TextInputAction.done,
              ),
              actions: [
                IconButton(
                  tooltip: l10n.tagColorTooltip,
                  icon: Icon(Icons.circle,
                      size: WanxIconSize.standard, color: colorValue),
                  onPressed: () async {
                    final picked = await showRgbColorPicker(
                      context: context,
                      initialColor: colorValue,
                    );
                    if (picked != null) {
                      setStateDialog(() {
                        colorValue = picked;
                      });
                      await onColorChange(colorValue);
                    }
                  },
                ),
                TextButton(
                  onPressed: () => Navigator.of(dialogContext).pop(),
                  child: Text(l10n.commonCancel),
                ),
                FilledButton(
                  onPressed: () async {
                    final newName = controller.text.trim();
                    if (newName.isEmpty) return;
                    await onRename(newName);
                    if (context.mounted) Navigator.of(dialogContext).pop();
                  },
                  child: Text(l10n.commonSave),
                ),
              ],
            );
          },
        );
      },
    );
    controller.dispose();
  }
}
