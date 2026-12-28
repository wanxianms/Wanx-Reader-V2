import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:flutter/material.dart';

/// Empty state, unified with the bookshelf empty state.
class StatisticsTips extends StatelessWidget {
  const StatisticsTips({super.key});

  @override
  Widget build(BuildContext context) {
    return WanxStateView(
      icon: Icons.bar_chart_outlined,
      title: L10n.of(context).statisticsTips_1,
      message: L10n.of(context).statisticsTips_2,
    );
  }
}
