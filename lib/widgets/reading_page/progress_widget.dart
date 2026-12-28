import 'dart:async';

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/book_player/epub_player.dart';
import 'package:anx_reader/page/reading_page.dart';
import 'package:flutter/material.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';

class ProgressWidget extends StatefulWidget {
  final GlobalKey<EpubPlayerState> epubPlayerKey;
  final Function(bool) showOrHideAppBarAndBottomBar;

  const ProgressWidget({
    super.key,
    required this.epubPlayerKey,
    required this.showOrHideAppBarAndBottomBar,
  });

  @override
  State<ProgressWidget> createState() => _ProgressWidgetState();
}

class _ProgressWidgetState extends State<ProgressWidget> {
  Timer? _sliderTimer;
  double _readProgress = 0.0;

  @override
  void initState() {
    super.initState();
    _readProgress = epubPlayerKey.currentState!.percentage;
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: WanxSpace.lg),
      child: Column(
        children: [
          const SizedBox(height: WanxSpace.md),
          Text(
            widget.epubPlayerKey.currentState!.chapterTitle,
            textAlign: TextAlign.center,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: WanxType.title3,
              fontFamily: 'SourceHanSerif',
              fontWeight: FontWeight.bold,
            ),
          ),
          const Divider(),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceAround,
            children: [
              IconButton(
                icon: const Icon(Icons.arrow_back),
                tooltip:
                    MaterialLocalizations.of(context).previousPageTooltip,
                onPressed: () {
                  setState(() {
                    widget.epubPlayerKey.currentState!.prevChapter();
                  });
                },
              ),
              Expanded(
                child: Slider(
                  inactiveColor:
                      Theme.of(context).colorScheme.surfaceContainerHighest,
                  label: '${(_readProgress * 100).round()}%',
                  semanticFormatterCallback: (value) =>
                      '${L10n.of(context).bookshelfProgress} '
                      '${(value * 100).round()}%',
                  value: _readProgress,
                  onChanged: (value) {
                    setState(() {
                      _readProgress = value;
                    });
                    _sliderTimer?.cancel();
                    _sliderTimer = Timer(
                      const Duration(milliseconds: 100),
                      () async {
                        await widget.epubPlayerKey.currentState!
                            .goToPercentage(value);
                        Timer(const Duration(milliseconds: 300), () {
                          setState(() {});
                        });
                      },
                    );
                  },
                ),
              ),
              IconButton(
                icon: const Icon(Icons.arrow_forward),
                tooltip: MaterialLocalizations.of(context).nextPageTooltip,
                onPressed: () {
                  setState(() {
                    widget.epubPlayerKey.currentState!.nextChapter();
                  });
                },
              ),
            ],
          ),
          Row(
            children: [
              ProgressDisplay(
                mainText: widget.epubPlayerKey.currentState!.chapterCurrentPage
                    .toString(),
                subText: L10n.of(context).readingPageCurrentPage,
              ),
              ProgressDisplay(
                mainText: widget.epubPlayerKey.currentState!.chapterTotalPages
                    .toString(),
                subText: L10n.of(context).readingPageChapterPages,
              ),
              ProgressDisplay(
                mainText: (widget.epubPlayerKey.currentState!.percentage * 100)
                    .toStringAsFixed(2),
                subText: '%',
              ),
            ],
          ),
          const SizedBox(height: WanxSpace.md),
        ],
      ),
    );
  }
}

class ProgressDisplay extends StatelessWidget {
  const ProgressDisplay({
    super.key,
    required this.mainText,
    required this.subText,
  });

  final String mainText;
  final String subText;

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: Column(
        children: [
          Text(
            mainText,
            textAlign: TextAlign.center,
            style: const TextStyle(
              fontSize: WanxType.title3,
              fontFamily: 'SourceHanSerif',
              fontWeight: FontWeight.bold,
            ),
          ),
          Text(
            subText,
            textAlign: TextAlign.center,
            style: const TextStyle(
              fontSize: WanxType.caption2,
              fontFamily: 'SourceHanSerif',
              // 11pt is the floor; light weights fail legibility there.
              fontWeight: FontWeight.w500,
            ),
          )
        ],
      ),
    );
  }
}
