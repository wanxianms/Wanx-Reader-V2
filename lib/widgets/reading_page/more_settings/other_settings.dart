import 'package:anx_reader/utils/platform_utils.dart';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/page_turn_mode.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/reading_page.dart';
import 'package:anx_reader/utils/ui/status_bar.dart';
import 'package:anx_reader/widgets/common/anx_segmented_button.dart';
import 'package:anx_reader/widgets/reading_page/more_settings/page_turning/diagram.dart';
import 'package:anx_reader/widgets/reading_page/more_settings/page_turning/page_turn_dropdown.dart';
import 'package:anx_reader/widgets/reading_page/more_settings/page_turning/types_and_icons.dart';
import 'package:flutter/material.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';

class OtherSettings extends StatefulWidget {
  const OtherSettings({super.key});

  @override
  State<OtherSettings> createState() => _OtherSettingsState();
}

class _OtherSettingsState extends State<OtherSettings> {
  @override
  Widget build(BuildContext context) {
    Widget screenTimeout() {
      return ListTile(
        contentPadding: EdgeInsets.zero,
        title: Text(
          L10n.of(context).readingPageScreenTimeout,
          style: Theme.of(context).textTheme.titleMedium,
        ),
        leadingAndTrailingTextStyle: TextStyle(
          fontSize: WanxType.callout,
          color: Theme.of(context).textTheme.bodyLarge!.color,
        ),
        subtitle: Row(
          children: [
            Text(L10n.of(context).commonMinutes(Prefs().awakeTime)),
            Expanded(
              child: Slider(
                  min: 0,
                  max: 60,
                  label: Prefs().awakeTime.toString(),
                  semanticFormatterCallback: (value) =>
                      '${L10n.of(context).readingPageScreenTimeout} '
                      '${L10n.of(context).commonMinutes(value.toInt())}',
                  value: Prefs().awakeTime.toDouble(),
                  onChangeEnd: (value) => setState(() {
                        readingPageKey.currentState
                            ?.setAwakeTimer(value.toInt());
                      }),
                  onChanged: (value) => setState(() {
                        Prefs().awakeTime = value.toInt();
                      })),
            ),
          ],
        ),
      );
    }

    Widget fullScreen() {
      return SwitchListTile(
        contentPadding: EdgeInsets.zero,
        value: Prefs().hideStatusBar,
        onChanged: (bool value) => setState(() {
          Prefs().saveHideStatusBar(value);
          if (value) {
            hideStatusBar();
          } else {
            showStatusBar();
          }
        }),
        title: Text(L10n.of(context).readingPageFullScreen),
      );
    }

    Widget pageTurningControl() {
      int currentType = Prefs().pageTurningType;
      ScrollController scrollController = ScrollController();
      PageTurnMode currentMode = PageTurnMode.fromCode(Prefs().pageTurnMode);

      return StatefulBuilder(builder: (
        BuildContext context,
        void Function(void Function()) setState,
      ) {
        void onTap(int index) {
          setState(() {
            Prefs().pageTurningType = index;
            currentType = index;
          });
        }

        void onModeChanged(Set<PageTurnMode> selected) {
          setState(() {
            currentMode = selected.first;
            Prefs().pageTurnMode = selected.first.code;
          });
        }

        void onCustomConfigChanged(int index, PageTurningType type) {
          List<int> config = Prefs().customPageTurnConfig;
          config[index] = type.index;
          Prefs().customPageTurnConfig = config;
        }

        return ListTile(
          contentPadding: EdgeInsets.zero,
          title: Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: WanxSpace.md,
            runSpacing: WanxSpace.sm,
            children: [
              Text(
                L10n.of(context).readingPagePageTurningMethod,
                style: Theme.of(context).textTheme.titleMedium,
              ),
              AnxSegmentedButton<PageTurnMode>(
                segments: [
                  SegmentButtonItem(
                    value: PageTurnMode.simple,
                    label: L10n.of(context).pageTurnModeSimple,
                  ),
                  SegmentButtonItem(
                    value: PageTurnMode.custom,
                    label: L10n.of(context).pageTurnModeCustom,
                  ),
                ],
                selected: {currentMode},
                onSelectionChanged: onModeChanged,
              ),
            ],
          ),
          subtitle: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SizedBox(height: WanxSpace.md),
              if (currentMode == PageTurnMode.simple) ...[
                SizedBox(
                  height: 120,
                  child: ListView.builder(
                    controller: scrollController,
                    itemCount: pageTurningTypes.length,
                    shrinkWrap: true,
                    scrollDirection: Axis.horizontal,
                    itemBuilder: (context, index) {
                      return Padding(
                        padding: const EdgeInsets.all(WanxSpace.sm),
                        child: getPageTurningDiagram(
                          context,
                          pageTurningTypes[index],
                          pageTurningIcons[index],
                          currentType == index,
                          () {
                            onTap(index);
                          },
                        ),
                      );
                    },
                  ),
                ),
              ] else ...[
                Text(
                  L10n.of(context).customPageTurnConfig,
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
                const SizedBox(height: WanxSpace.sm),
                Column(
                  children: [
                    for (int row = 0; row < 3; row++)
                      Padding(
                        padding: const EdgeInsets.only(bottom: WanxSpace.sm),
                        child: Row(
                          children: [
                            for (int col = 0; col < 3; col++)
                              Expanded(
                                child: Padding(
                                  padding: EdgeInsets.only(
                                    right: col < 2 ? WanxSpace.sm : 0,
                                  ),
                                  child: Builder(
                                    builder: (context) {
                                      int index = row * 3 + col;
                                      List<int> config =
                                          Prefs().customPageTurnConfig;
                                      return PageTurnDropdown(
                                        value: PageTurningType
                                            .values[config[index]],
                                        onChanged: (type) {
                                          if (type != null) {
                                            setState(() {
                                              onCustomConfigChanged(
                                                  index, type);
                                            });
                                          }
                                        },
                                      );
                                    },
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                  ],
                ),
              ],
            ],
          ),
        );
      });
    }

    Widget autoTranslateSelection() {
      return SwitchListTile(
        contentPadding: EdgeInsets.zero,
        value: Prefs().autoTranslateSelection,
        onChanged: (bool value) => setState(() {
          Prefs().autoTranslateSelection = value;
        }),
        title: Text(L10n.of(context).readingPageAutoTranslateSelection),
      );
    }

    Widget autoSummaryPreviousContent() {
      final delayLabels = [
        L10n.of(context).readingPageAutoSummaryDelayEveryTime,
        L10n.of(context).readingPageAutoSummaryDelay30Minutes,
        L10n.of(context).readingPageAutoSummaryDelay3Hours,
        L10n.of(context).readingPageAutoSummaryDelayNextDay,
        L10n.of(context).readingPageAutoSummaryDelay3Days,
        L10n.of(context).readingPageAutoSummaryDelay1Week,
      ];
      return Column(
        children: [
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(L10n.of(context).readingPageAutoSummaryPreviousContent),
            value: Prefs().autoSummaryPreviousContent,
            onChanged: (bool value) => setState(() {
              Prefs().autoSummaryPreviousContent = value;
            }),
          ),
          if (Prefs().autoSummaryPreviousContent)
            Padding(
              padding: const EdgeInsets.only(left: WanxSpace.lg),
              child: Column(
                children: [
                  Row(
                    children: [
                      ConstrainedBox(
                        constraints: const BoxConstraints(
                            minWidth: WanxSpace.xxl + WanxSpace.xl,
                            maxWidth: WanxSpace.xxl * 3 + WanxSpace.xl),
                        child: Text(
                          delayLabels[Prefs().autoSummaryDelayLevel],
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ),
                      Expanded(
                        child: Slider(
                          min: 0,
                          max: 5,
                          divisions: 5,
                          value: Prefs().autoSummaryDelayLevel.toDouble(),
                          label:
                              delayLabels[Prefs().autoSummaryDelayLevel],
                          semanticFormatterCallback: (value) =>
                              delayLabels[value.toInt()],
                          onChanged: (value) => setState(() {
                            Prefs().autoSummaryDelayLevel = value.toInt();
                          }),
                        ),
                      ),
                    ],
                  ),
                  Padding(
                    padding: const EdgeInsets.only(bottom: WanxSpace.sm),
                    child: Text(
                      L10n.of(context).readingPageAutoSummaryDelaySubtitle(
                          delayLabels[Prefs().autoSummaryDelayLevel]),
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
                ],
              ),
            ),
        ],
      );
    }

    Widget autoMarkSelection() {
      return SwitchListTile(
        contentPadding: EdgeInsets.zero,
        value: Prefs().autoMarkSelection,
        onChanged: (bool value) => setState(() {
          Prefs().autoMarkSelection = value;
        }),
        title: Text(L10n.of(context).readingPageAutoMarkSelection),
        subtitle: Text(L10n.of(context).readingPageAutoMarkSelectionTips),
      );
    }

    Widget autoAdjustReadingTheme() {
      return SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: Text(L10n.of(context).readingPageAutoAdjustReadingTheme),
        subtitle: Text(L10n.of(context).readingPageAutoAdjustReadingThemeTips),
        value: Prefs().autoAdjustReadingTheme,
        onChanged: (bool value) => setState(() {
          Prefs().autoAdjustReadingTheme = value;
        }),
      );
    }

    Widget keyboardTurnPage() {
      return SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: Text(L10n.of(context).readingPageVolumeKeyTurnPage),
        value: Prefs().volumeKeyTurnPage,
        onChanged: (bool value) => setState(() {
          Prefs().volumeKeyTurnPage = value;
        }),
      );
    }

    Widget swapPageTurnArea() {
      return SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: Text(L10n.of(context).readingPageSwapPageTurnArea),
        subtitle: Text(L10n.of(context).readingPageSwapPageTurnAreaTips),
        value: Prefs().swapPageTurnArea,
        onChanged: (bool value) => setState(() {
          Prefs().swapPageTurnArea = value;
        }),
      );
    }

    Widget showMenuOnHover() {
      return SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: Text(L10n.of(context).readingPageShowMenuOnHover),
        subtitle: Text(L10n.of(context).readingPageShowMenuOnHoverTips),
        value: Prefs().showMenuOnHover,
        onChanged: (bool value) => setState(() {
          Prefs().showMenuOnHover = value;
        }),
      );
    }

    Widget keyboardShortcutTurnPage() {
      return SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: Text(L10n.of(context).readingPageKeyboardShortcutTurnPage),
        subtitle:
            Text(L10n.of(context).readingPageKeyboardShortcutTurnPageTips),
        value: Prefs().keyboardShortcutTurnPage,
        onChanged: (bool value) => setState(() {
          Prefs().keyboardShortcutTurnPage = value;
        }),
      );
    }

    return Container(
      padding: const EdgeInsets.all(WanxSpace.sm),
      child: Column(
        children: [
          fullScreen(),
          if (AnxPlatform.isAndroid) keyboardTurnPage(),
          // if (PageTurnMode.fromCode(Prefs().pageTurnMode) ==
          //     PageTurnMode.simple)
          swapPageTurnArea(),
          showMenuOnHover(),
          if (AnxPlatform.isDesktop) keyboardShortcutTurnPage(),
          autoAdjustReadingTheme(),
          autoTranslateSelection(),
          autoMarkSelection(),
          autoSummaryPreviousContent(),
          screenTimeout(),
          pageTurningControl(),
        ],
      ),
    );
  }
}
