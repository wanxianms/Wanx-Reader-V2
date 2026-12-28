import 'package:anx_reader/utils/date/convert_seconds.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

/// Shared line chart used for reading trend visualisations.
///
/// [cumulativeValues] drive the actual line path, while [dailySeconds] and
/// [dates] provide tooltip context.
class BookReadingChart extends StatefulWidget {
  const BookReadingChart({
    super.key,
    required this.cumulativeValues,
    required this.dailySeconds,
    required this.dates,
    this.maxY,
  });

  final List<int> cumulativeValues;
  final List<int> dailySeconds;
  final List<DateTime> dates;
  final double? maxY;

  @override
  State<BookReadingChart> createState() => _BookReadingChartState();
}

class _BookReadingChartState extends State<BookReadingChart> {
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final primaryColor = theme.colorScheme.primary;
    final formatter = DateFormat('M/d');

    final dataLength = widget.cumulativeValues.length;
    final effectiveMaxY = widget.maxY ??
        (dataLength == 0
            ? 1
            : widget.cumulativeValues.reduce((a, b) => a > b ? a : b) * 1.2);

    final totalDaily =
        widget.dailySeconds.fold<int>(0, (sum, value) => sum + value);
    final maxDaily = widget.dailySeconds.isEmpty
        ? 0
        : widget.dailySeconds.reduce((a, b) => a > b ? a : b);
    return Semantics(
      label:
          '阅读趋势图，共 ${widget.dailySeconds.length} 天，合计 ${convertSeconds(totalDaily)}，单日最高 ${convertSeconds(maxDaily)}',
      child: LineChart(
      LineChartData(
        lineTouchData: LineTouchData(
          enabled: true,
          touchTooltipData: LineTouchTooltipData(
            getTooltipColor: (_) =>
                Theme.of(context).colorScheme.surfaceContainerHighest,
            getTooltipItems: (List<LineBarSpot> touchedSpots) {
              return touchedSpots.map((spot) {
                final index = spot.x.toInt();
                if (index >= 0 && index < dataLength) {
                  final label = formatter.format(widget.dates[index]);
                  final daily = widget.dailySeconds[index];
                  return LineTooltipItem(
                    '$label · ${convertSeconds(daily)}',
                    TextStyle(
                      color: Theme.of(context).colorScheme.onSurface,
                      fontWeight: FontWeight.bold,
                      fontSize: WanxType.caption1,
                    ),
                  );
                }
                return null;
              }).toList();
            },
          ),
        ),
        gridData: FlGridData(show: false),
        titlesData: FlTitlesData(show: false),
        borderData: FlBorderData(show: false),
        minX: 0,
        maxX: dataLength > 0 ? (dataLength - 1).toDouble() : 0,
        minY: 0,
        maxY: effectiveMaxY <= 0 ? 1 : effectiveMaxY,
        lineBarsData: [
          LineChartBarData(
            spots: List.generate(
              dataLength,
              (index) => FlSpot(
                index.toDouble(),
                widget.cumulativeValues[index].toDouble(),
              ),
            ),
            isCurved: true,
            color: primaryColor,
            barWidth: 2,
            isStrokeCapRound: true,
            dotData: FlDotData(show: false),
            belowBarData: BarAreaData(
              show: true,
              gradient: LinearGradient(
                colors: [
                  primaryColor.withAlpha(75),
                  primaryColor.withAlpha(0),
                ],
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
              ),
            ),
          ),
        ],
      ),
      ),
    );
  }
}
