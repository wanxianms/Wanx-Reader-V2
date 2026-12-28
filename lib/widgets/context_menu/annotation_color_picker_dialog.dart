import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/constants/note_annotations.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:flutter/material.dart';
import 'package:flutter_colorpicker/flutter_colorpicker.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';

class AnnotationColorPickerResult {
  final String hexColor;
  final bool saveAsPreset;

  const AnnotationColorPickerResult({
    required this.hexColor,
    this.saveAsPreset = false,
  });
}

/// Dedicated color picker dialog for text annotations.
/// Kept separate from `showRgbColorPicker` so the 1.14 tag color picker remains untouched.
Future<AnnotationColorPickerResult?> showAnnotationColorPickerDialog({
  required BuildContext context,
  required Color initialColor,
  VoidCallback? onPresetsChanged,
}) async {
  Color pickedColor = initialColor.withAlpha(0xFF);

  return showDialog<AnnotationColorPickerResult>(
    context: context,
    builder: (dialogContext) {
      final l10n = L10n.of(context);
      return StatefulBuilder(
        builder: (context, setStateDialog) {
          final presets = Prefs().annotationColors;
          final currentHex = colorToAnnotationHex(pickedColor);
          final isAlreadyPreset = presets.contains(currentHex);
          final colorScheme = Theme.of(context).colorScheme;

          return AlertDialog(
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(WanxRadius.xl),
            ),
            titlePadding: const EdgeInsets.only(
                left: WanxSpace.xl20, top: WanxSpace.lg, right: WanxSpace.md),
            contentPadding: const EdgeInsets.fromLTRB(WanxSpace.xl20, WanxSpace.md, WanxSpace.xl20, WanxSpace.sm),
            actionsPadding: const EdgeInsets.only(
                left: WanxSpace.md, right: WanxSpace.md, bottom: WanxSpace.md),
            title: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Expanded(
                  child: Text(
                    l10n.annotationColorPaletteTitle,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                TextButton(
                  onPressed: () {
                    Prefs().resetAnnotationColors();
                    onPresetsChanged?.call();
                    setStateDialog(() {});
                    AnxToast.show(l10n.annotationColorResetSuccess);
                  },
                  child: Text(l10n.commonReset),
                ),
              ],
            ),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  ColorPicker(
                    hexInputBar: true,
                    enableAlpha: false,
                    pickerColor: pickedColor,
                    onColorChanged: (Color color) {
                      setStateDialog(() {
                        pickedColor = color.withAlpha(0xFF);
                      });
                    },
                    pickerAreaHeightPercent: 0.45,
                  ),
                  const SizedBox(height: WanxSpace.sm),
                  Text(
                    l10n.annotationColorPresetsLabel,
                    style: Theme.of(context).textTheme.labelMedium,
                  ),
                  const SizedBox(height: WanxSpace.sm),
                  Wrap(
                    spacing: WanxSpace.md,
                    runSpacing: WanxSpace.md,
                    children: presets.map((hex) {
                      final isSelected = hex == currentHex;
                      final canRemove = presets.length > 1;
                      final swatchColor =
                          annotationHexToColor(hex, alpha: 0xFF);
                      final checkColor = swatchColor.computeLuminance() > 0.5
                          ? WanxSemantic.labelLight
                          : WanxSemantic.labelDark;

                      return SizedBox(
                        width: kWanxMinTouchTarget,
                        height: kWanxMinTouchTarget,
                        child: Stack(
                          clipBehavior: Clip.none,
                          children: [
                            Positioned.fill(
                              child: Semantics(
                                button: true,
                                selected: isSelected,
                                label:
                                    '${l10n.annotationColorPresetsLabel} #$hex',
                                child: Tooltip(
                                  message: '#$hex',
                                  child: Material(
                                    color: colorScheme.surface.withAlpha(0),
                                    shape: const CircleBorder(),
                                    clipBehavior: Clip.antiAlias,
                                    child: InkWell(
                                      customBorder: const CircleBorder(),
                                      onTap: () {
                                        setStateDialog(() {
                                          pickedColor = swatchColor;
                                        });
                                      },
                                      child: Container(
                                        decoration: BoxDecoration(
                                          color: swatchColor,
                                          shape: BoxShape.circle,
                                          border: Border.all(
                                            color: isSelected
                                                ? colorScheme.onSurface
                                                : colorScheme.outlineVariant,
                                            width: isSelected ? 2.5 : 1,
                                          ),
                                        ),
                                        child: isSelected
                                            ? Icon(
                                                Icons.check,
                                                size: WanxIconSize.sm,
                                                color: checkColor,
                                              )
                                            : null,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            if (canRemove)
                              Positioned(
                                top: -WanxSpace.md,
                                right: -WanxSpace.md,
                                child: Semantics(
                                  button: true,
                                  label: '${l10n.commonDelete} #$hex',
                                  child: Tooltip(
                                    message: l10n.commonDelete,
                                    child: Material(
                                      color:
                                          colorScheme.surface.withAlpha(0),
                                      shape: const CircleBorder(),
                                      clipBehavior: Clip.antiAlias,
                                      child: InkWell(
                                        customBorder: const CircleBorder(),
                                        onTap: () {
                                          Prefs()
                                              .removeAnnotationColor(hex);
                                          onPresetsChanged?.call();
                                          setStateDialog(() {});
                                        },
                                        child: SizedBox(
                                          width: kWanxMinTouchTarget,
                                          height: kWanxMinTouchTarget,
                                          child: Center(
                                            child: Container(
                                              width: WanxIconSize.md,
                                              height: WanxIconSize.md,
                                              decoration: BoxDecoration(
                                                color: colorScheme
                                                    .surfaceContainerHighest,
                                                shape: BoxShape.circle,
                                                border: Border.all(
                                                  color: colorScheme
                                                      .outlineVariant,
                                                  width: 0.8,
                                                ),
                                              ),
                                              child: Icon(
                                                Icons.close,
                                                size: WanxIconSize.xs,
                                                color: colorScheme
                                                    .onSurfaceVariant,
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      );
                    }).toList(),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: Text(l10n.commonCancel),
              ),
              if (!isAlreadyPreset)
                TextButton(
                  onPressed: () {
                    Navigator.of(dialogContext).pop(
                      AnnotationColorPickerResult(
                        hexColor: currentHex,
                        saveAsPreset: true,
                      ),
                    );
                  },
                  child: Text(l10n.annotationColorAddPreset),
                ),
              FilledButton(
                onPressed: () {
                  Navigator.of(dialogContext).pop(
                    AnnotationColorPickerResult(
                      hexColor: currentHex,
                      saveAsPreset: false,
                    ),
                  );
                },
                child: Text(l10n.commonApply),
              ),
            ],
          );
        },
      );
    },
  );
}
