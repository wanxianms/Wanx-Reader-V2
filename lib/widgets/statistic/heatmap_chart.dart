import 'package:anx_reader/providers/heatmap_data.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:anx_reader/providers/statistic_data.dart';
import 'package:flutter/material.dart';
import 'package:flutter_heatmap_calendar/flutter_heatmap_calendar.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class HeatmapChart extends ConsumerWidget {
  const HeatmapChart({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final statisticData = ref.watch(heatmapDataProvider);

    return statisticData.when(
      loading: () => const WanxStateView(
        icon: Icons.hourglass_top_outlined,
        title: '正在加载阅读热力图…',
        compact: true,
      ),
      error: (error, stack) => WanxStateView(
        icon: Icons.error_outline,
        title: '阅读热力图加载失败',
        message: '$error',
        tone: WanxTone.danger,
        compact: true,
      ),
      data: (data) => Semantics(
        label: '阅读热力图，可点选日期查看当天阅读记录',
        child: HeatMap(
      showColorTip: false,
      blockBorder: Border.all(
        color: Theme.of(context).colorScheme.outlineVariant,
        style: BorderStyle.solid,
        width: 0.25,
        strokeAlign: BorderSide.strokeAlignOutside,
      ),
      defaultColor: Theme.of(context).colorScheme.surfaceContainerHighest,
      datasets: data,
      colorMode: ColorMode.opacity,
      showText: false,
      scrollable: true,
      colorsets: {
        1: Theme.of(context).colorScheme.primary,
      },
      onClick: (value) {
        ref.read(statisticDataProvider.notifier).setIsSelectingDay(true, value);
      },
        ),
      ),
    );
  }
}
