import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/providers/dashboard_tiles_provider.dart';
import 'package:anx_reader/providers/total_reading_time.dart';
import 'package:anx_reader/widgets/common/anx_button.dart';
import 'package:anx_reader/widgets/common/async_skeleton_wrapper.dart';
import 'package:anx_reader/widgets/common/container/filled_container.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:anx_reader/widgets/highlight_digit.dart';
import 'package:anx_reader/widgets/statistic/dashboard_tiles/dashboard_tile_registry.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:introduction_screen/introduction_screen.dart';

// Provider to track current page index in IntroductionScreen
final _currentPageIndexProvider = StateProvider<int>((ref) => 0);

class StatisticsDashboardTitle extends ConsumerStatefulWidget {
  const StatisticsDashboardTitle({super.key});

  @override
  ConsumerState<ConsumerStatefulWidget> createState() =>
      _StatisticDashboardTitleState();
}

class _StatisticDashboardTitleState
    extends ConsumerState<StatisticsDashboardTitle> {
  @override
  Widget build(BuildContext context) {
    final tilesState = ref.watch(dashboardTilesProvider);
    final notifier = ref.read(dashboardTilesProvider.notifier);
    final availableTiles = notifier.availableTiles;
    final l10n = L10n.of(context);

    void showAddTileSheet() {
      if (availableTiles.isEmpty) return;
      showModalBottomSheet(
        context: context,
        isScrollControlled: true,
        backgroundColor: Theme.of(context).colorScheme.surface.withValues(alpha: 0),
        builder: (context) {
          return AddTileSheetContent();
        },
      );
    }

    return Row(
      children: [
        const Expanded(child: TotalReadTime()),
        if (tilesState.isEditing)
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              IconButton(
                onPressed: availableTiles.isEmpty ? null : showAddTileSheet,
                icon: const Icon(Icons.add),
                tooltip: l10n.statisticsDashboardAddCard,
              ),
              // IconButton(
              //   onPressed: notifier.discardChanges,
              //   icon: const Icon(Icons.close),
              //   tooltip: 'Discard',
              // ),
              const SizedBox(width: WanxSpace.sm),
              IconButton(
                onPressed: notifier.saveLayout,
                icon: const Icon(Icons.save),
                tooltip: l10n.commonSave,
              ),
            ],
          ),
      ],
    );
  }
}

class AddTileSheetContent extends ConsumerStatefulWidget {
  const AddTileSheetContent({super.key});

  @override
  ConsumerState<ConsumerStatefulWidget> createState() =>
      _AddTileSheetContentState();
}

class _AddTileSheetContentState extends ConsumerState<AddTileSheetContent> {
  late final List<StatisticsDashboardTileType> availableTiles;

  @override
  void initState() {
    super.initState();
    final notifier = ref.read(dashboardTilesProvider.notifier);
    availableTiles = notifier.availableTiles;
  }

  @override
  Widget build(BuildContext context) {
    final notifier = ref.read(dashboardTilesProvider.notifier);

    final currentIndex = ref.watch(_currentPageIndexProvider);

    // Bounds checking to prevent IndexError
    if (availableTiles.isEmpty) {
      return const SizedBox.shrink();
    }

    // Ensure currentIndex is within valid bounds
    final validIndex = currentIndex.clamp(0, availableTiles.length - 1);
    if (currentIndex != validIndex) {
      // Schedule index correction for next frame
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          ref.read(_currentPageIndexProvider.notifier).state = validIndex;
        }
      });
    }
    final l10n = L10n.of(context);

    return FilledContainer(
      color: Theme.of(context).scaffoldBackgroundColor,
      height: MediaQuery.of(context).size.height * 0.6,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(WanxSpace.lg),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    l10n.statisticsDashboardAddTileTitle,
                    style:
                        Theme.of(context).textTheme.headlineSmall?.copyWith(
                              fontWeight: FontWeight.bold,
                            ),
                  ),
                ),
                IconButton(
                  onPressed: () => Navigator.pop(context),
                  tooltip: MaterialLocalizations.of(context)
                      .closeButtonTooltip,
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
          ),
          // Introduction Screen
          Expanded(
            child: IntroductionScreen(
              showDoneButton: false,
              pages: availableTiles.map((type) {
                final dashboardTile = dashboardTileRegistry[type]!;
                final metadata = dashboardTile.metadata;
                return PageViewModel(
                    titleWidget: Text(
                      metadata.title,
                      style: Theme.of(context).textTheme.headlineMedium,
                    ),
                    bodyWidget: Column(
                      children: [
                        SizedBox(
                            height: dashboardTile.tileSize(context).height,
                            width: dashboardTile.tileSize(context).width,
                            child: dashboardTile.buildTile(context, ref)),
                        SizedBox(height: WanxSpace.xxl + WanxSpace.sm),
                        Text(
                          metadata.description,
                          style: Theme.of(context).textTheme.bodyLarge,
                          textAlign: TextAlign.center,
                        ),
                      ],
                    ),
                    decoration: PageDecoration(
                      bodyPadding: EdgeInsets.zero,
                      pageMargin: EdgeInsets.zero,
                    ));
              }).toList(),
              onDone: () {
                // Navigator.pop(context);
              },
              onChange: (index) {
                ref.read(_currentPageIndexProvider.notifier).state = index;
              },
              showBackButton: false,
              showNextButton: false,
              dotsDecorator: DotsDecorator(
                size: const Size.square(WanxSpace.sm),
                activeSize: const Size(WanxSpace.xl20, WanxSpace.sm),
                activeColor: Theme.of(context).colorScheme.primary,
                color: Theme.of(context).colorScheme.onSurfaceVariant.withValues(alpha: 0.26),
                spacing: const EdgeInsets.symmetric(horizontal: WanxSpace.xs),
                activeShape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(WanxRadius.sheet),
                ),
              ),
            ),
          ),
          // Add Button
          Padding(
            padding: const EdgeInsets.all(WanxSpace.lg),
            child: SizedBox(
              width: double.infinity,
              child: AnxButton.icon(
                disabled:
                    notifier.workingTiles.contains(availableTiles[validIndex]),
                onPressed: () {
                  notifier.addTile(availableTiles[validIndex]);
                  setState(() {});
                },
                icon: const Icon(Icons.add),
                label: Text(
                  l10n.statisticsDashboardAddTileButton(
                    dashboardTileRegistry[availableTiles[validIndex]]!
                        .metadata
                        .title,
                  ),
                  style: const TextStyle(fontSize: WanxType.callout),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class TotalReadTime extends ConsumerWidget {
  const TotalReadTime({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    TextStyle textStyle = const TextStyle(
      fontSize: WanxType.title1,
      fontWeight: FontWeight.bold,
    );

    TextStyle digitStyle = const TextStyle(
      fontSize: WanxType.title2,
      fontWeight: FontWeight.bold,
    );

    return AsyncSkeletonWrapper<int>(
        asyncValue: ref.watch(totalReadingTimeProvider),
        builder: (seconds, _) {
          final hours = seconds ~/ 3600;
          final minutes = (seconds % 3600) ~/ 60;

          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                children: [
                  highlightDigit(
                    context,
                    L10n.of(context).commonHours(hours),
                    digitStyle,
                    textStyle,
                  ),
                  highlightDigit(
                    context,
                    L10n.of(context).commonMinutes(minutes),
                    digitStyle,
                    textStyle,
                  ),
                ],
              ),
              Text(
                '${Prefs().beginDate.toString().substring(0, 10)} ${L10n.of(context).statisticToPresent}',
                style: TextStyle(
                  fontSize: WanxType.callout,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              )
            ],
          );
        });
  }
}
