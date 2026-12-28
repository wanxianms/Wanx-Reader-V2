import 'package:flutter/material.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';

enum PageTurningType {
  none,
  next,
  prev,
  menu,
}

Widget getPageTurningDiagram(
  BuildContext context,
  List<PageTurningType> types,
  List<int> iconPosition,
  bool selected,
  Function() onTap,
) {
  final scheme = Theme.of(context).colorScheme;
  return Semantics(
    button: true,
    selected: selected,
    onTap: onTap,
    child: GestureDetector(
    onTap: onTap,
    child: Container(
      width: 100,
      padding: const EdgeInsets.all(WanxSpace.md),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(WanxRadius.control),
        border: Border.all(
          color:
              selected ? scheme.primary : scheme.outlineVariant,
          width: 1,
        ),
      ),
      child: GridView.builder(
        gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: 3,
        ),
        itemBuilder: (context, index) {
          return Container(
            // Zone coding by semantic tone + arrow/menu glyphs, so
            // meaning is never colour alone (accessibility.md).
            color: types[index] == PageTurningType.next
                ? scheme.error.withAlpha(100)
                : types[index] == PageTurningType.prev
                    ? scheme.primary.withAlpha(100)
                    : types[index] == PageTurningType.menu
                        ? scheme.tertiary.withAlpha(100)
                        : types[index] == PageTurningType.none
                            ? scheme.outlineVariant.withAlpha(100)
                            : scheme.surface,
            child: Center(
              child: iconPosition.contains(index)
                  ? Icon(
                      index == iconPosition[0]
                          ? Icons.arrow_forward
                          : index == iconPosition[1]
                              ? Icons.arrow_back
                              : index == iconPosition[2]
                                  ? Icons.menu
                                  : null,
                      size: WanxSpace.md,
                      color: scheme.onSurface,
                    )
                  : null,
            ),
          );
        },
        itemCount: 9,
      ),
    ),
    ),
  );
}
