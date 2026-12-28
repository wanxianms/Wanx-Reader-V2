import 'package:anx_reader/providers/statistic_data.dart';
import 'package:anx_reader/utils/date/convert_seconds.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class StatisticChart extends ConsumerStatefulWidget {
  final List<int> readingTime;
  final List<String> xLabels;

  const StatisticChart(
      {super.key, required this.readingTime, required this.xLabels});

  @override
  ConsumerState<StatisticChart> createState() => _StatisticChartState();
}

class _StatisticChartState extends ConsumerState<StatisticChart> {
  int? touchedIndex;

  Color get bottomColor => Theme.of(context).colorScheme.primary;

  Color get topColor =>
      Theme.of(context).colorScheme.primary.withValues(alpha: 0.5);

  @override
  Widget build(BuildContext context) {
    if (widget.readingTime.isEmpty) {
      return const WanxStateView(
        icon: Icons.bar_chart_outlined,
        title: '暂无阅读统计',
        compact: true,
      );
    }
    final total =
        widget.readingTime.fold<int>(0, (sum, value) => sum + value);
    final maxValue =
        widget.readingTime.reduce((a, b) => a > b ? a : b);
    return Semantics(
      label:
          '阅读时长柱状图，共 ${widget.readingTime.length} 个周期，合计 ${convertSeconds(total)}，单周期最高 ${convertSeconds(maxValue)}',
      child: BarChart(
        BarChartData(
          barTouchData: barTouchData,
          titlesData: titlesData,
          borderData: borderData,
          barGroups: barGroups,
          gridData: const FlGridData(show: false),
          alignment: BarChartAlignment.spaceAround,
          maxY: maxValue * 1.2,
        ),
      ),
    );
  }

  BarTouchData get barTouchData {
    return BarTouchData(
      enabled: true,
      touchTooltipData: BarTouchTooltipData(
        getTooltipColor: (BarChartGroupData group) {
          return Theme.of(context).colorScheme.surfaceContainerHighest;
        },
        getTooltipItem: (group, groupIndex, rod, rodIndex) {
          if (touchedIndex != null && group.x.toInt() == touchedIndex) {
            return BarTooltipItem(
              convertSeconds(widget.readingTime[group.x.toInt()]),
              TextStyle(
                color: Theme.of(context).colorScheme.onSurface,
                fontWeight: FontWeight.bold,
                fontSize: WanxType.caption1,
              ),
            );
          }
          return null;
        },
      ),
      touchCallback: (FlTouchEvent event, BarTouchResponse? response) {
        if (response?.spot != null) {
          setState(() {
            touchedIndex = response!.spot!.touchedBarGroupIndex;
            if (event is FlTapUpEvent) {
              if (widget.readingTime.length == 12) {
                ref
                    .read(statisticDataProvider.notifier)
                    .touchMonth(touchedIndex!);
              } else {
                ref
                    .read(statisticDataProvider.notifier)
                    .touchDay(widget.xLabels.length, touchedIndex!);
              }
            }
          });
        }
      },
    );
  }

  FlTitlesData get titlesData => FlTitlesData(
        show: true,
        bottomTitles: AxisTitles(
          sideTitles: SideTitles(
            showTitles: true,
            reservedSize: 30,
            getTitlesWidget: getTitles,
          ),
        ),
        leftTitles: const AxisTitles(
          sideTitles: SideTitles(showTitles: false),
        ),
        topTitles: const AxisTitles(
          sideTitles: SideTitles(showTitles: false),
        ),
        rightTitles: const AxisTitles(
          sideTitles: SideTitles(showTitles: false),
        ),
      );

  FlBorderData get borderData => FlBorderData(
        show: false,
      );

  LinearGradient get _barsGradient => LinearGradient(
        colors: [
          bottomColor,
          topColor,
        ],
        begin: Alignment.bottomCenter,
        end: Alignment.topCenter,
      );

  List<BarChartGroupData> get barGroups {
    List<BarChartGroupData> barGroups = [];
    for (int i = 0; i < widget.readingTime.length; i++) {
      barGroups.add(
        BarChartGroupData(
          x: i,
          barRods: [
            BarChartRodData(
              toY: widget.readingTime[i].toDouble(),
              gradient: _barsGradient,
            ),
          ],
          showingTooltipIndicators: [0],
        ),
      );
    }
    return barGroups;
  }

  SideTitleWidget getTitles(double value, TitleMeta meta) {
    var style = TextStyle(
      color: Theme.of(context).colorScheme.onSurfaceVariant,
      fontWeight: FontWeight.bold,
      fontSize: WanxType.subhead,
    );
    return SideTitleWidget(
        meta: meta,
        child: Text(
          widget.xLabels[value.toInt()],
          style: style,
        ));
  }
}
