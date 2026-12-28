import 'dart:async';

import 'package:anx_reader/enums/reading_info.dart';
import 'package:anx_reader/models/reading_info.dart';
import 'package:anx_reader/page/book_player/minute_clock.dart';
import 'package:battery_plus/battery_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:iconsx_plus/iconsx_plus.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';

/// Reading metadata with a single battery reading shared by all visible slots.
class ReadingInfoBar extends StatefulWidget {
  const ReadingInfoBar({
    super.key,
    required this.settings,
    required this.color,
    required this.chapterTitle,
    required this.chapterPage,
    required this.chapterPages,
    required this.bookProgress,
  });

  final ReadingInfoModel settings;
  final Color color;
  final String chapterTitle;
  final int chapterPage;
  final int chapterPages;
  final double bookProgress;

  bool get _showBattery => [
        settings.header.left,
        settings.header.center,
        settings.header.right,
        settings.footer.left,
        settings.footer.center,
        settings.footer.right,
      ].any((slot) =>
          slot == ReadingInfoEnum.battery ||
          slot == ReadingInfoEnum.batteryAndTime);

  @override
  State<ReadingInfoBar> createState() => _ReadingInfoBarState();
}

class _ReadingInfoBarState extends State<ReadingInfoBar> {
  static const _refreshInterval = Duration(minutes: 1);
  static const _unavailableRetryInterval = Duration(minutes: 5);
  int? _batteryLevel;
  Timer? _batteryTimer;
  bool _readingBattery = false;

  @override
  void initState() {
    super.initState();
    unawaited(_refreshBattery());
  }

  @override
  void didUpdateWidget(covariant ReadingInfoBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget._showBattery == widget._showBattery) return;
    if (widget._showBattery) {
      unawaited(_refreshBattery());
    } else {
      _batteryTimer?.cancel();
      _batteryTimer = null;
      _batteryLevel = null;
    }
  }

  Future<void> _refreshBattery() async {
    if (!widget._showBattery || _readingBattery) return;
    _readingBattery = true;
    int? nextLevel;
    try {
      final level = await Battery().batteryLevel;
      if (level >= 0 && level <= 100) nextLevel = level;
    } on PlatformException {
      // Windows reports some devices without a battery the same way as a
      // failed native read. Hide this optional indicator and retry later.
    } on MissingPluginException {
      // This build does not supply a battery plugin.
    } finally {
      _readingBattery = false;
      if (mounted && widget._showBattery) {
        if (_batteryLevel != nextLevel) {
          setState(() => _batteryLevel = nextLevel);
        }
        _batteryTimer = Timer(
          nextLevel == null ? _unavailableRetryInterval : _refreshInterval,
          _refreshBattery,
        );
      }
    }
  }

  @override
  void dispose() {
    _batteryTimer?.cancel();
    super.dispose();
  }

  Widget _battery(TextStyle style, int level) {
    final fontSize = style.fontSize ?? WanxType.caption2;
    return Stack(
      alignment: Alignment.center,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(0, fontSize * 0.08, WanxSpace.xs / 2, 0),
          child: Text('$level',
              style: TextStyle(color: widget.color, fontSize: fontSize - 1)),
        ),
        Icon(HeroIcons.battery_0, size: fontSize * 2.7, color: widget.color),
      ],
    );
  }

  Widget _slot(ReadingInfoEnum slot, TextStyle style) {
    final level = _batteryLevel;
    switch (slot) {
      case ReadingInfoEnum.chapterTitle:
        return Text(widget.chapterTitle,
            style: style, maxLines: 1, overflow: TextOverflow.ellipsis);
      case ReadingInfoEnum.chapterProgress:
        return Text('${widget.chapterPage}/${widget.chapterPages}',
            style: style);
      case ReadingInfoEnum.bookProgress:
        return Text('${(widget.bookProgress * 100).toStringAsFixed(2)}%',
            style: style);
      case ReadingInfoEnum.battery:
        return level == null ? const SizedBox() : _battery(style, level);
      case ReadingInfoEnum.time:
        return MinuteClock(textStyle: style);
      case ReadingInfoEnum.batteryAndTime:
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (level != null) ...[
              _battery(style, level),
              const SizedBox(width: WanxSpace.xs),
            ],
            MinuteClock(textStyle: style),
          ],
        );
      case ReadingInfoEnum.none:
        return const SizedBox(width: WanxSpace.xxl);
    }
  }

  Widget _section(ReadingInfoSectionModel settings, {required bool header}) {
    final style = TextStyle(
      // 80% of the book text colour: secondary, but still legible
      // against the page background in both reading themes.
      color: widget.color.withAlpha(204),
      // User setting can go below the 11pt floor; clamp for display.
      fontSize: settings.fontSize < WanxType.caption2
          ? WanxType.caption2
          : settings.fontSize,
    );
    return Padding(
      padding: EdgeInsets.only(
        top: header ? settings.verticalMargin : 0,
        bottom: header ? 0 : settings.verticalMargin,
        left: settings.leftMargin,
        right: settings.rightMargin,
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Flexible(child: _slot(settings.left, style)),
          Flexible(child: _slot(settings.center, style)),
          Flexible(child: _slot(settings.right, style)),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _section(widget.settings.header, header: true),
        const Spacer(),
        _section(widget.settings.footer, header: false),
      ],
    );
  }
}
