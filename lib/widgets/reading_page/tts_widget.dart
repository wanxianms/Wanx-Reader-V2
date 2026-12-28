import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/service/tts/base_tts.dart';
import 'package:anx_reader/service/tts/tts_handler.dart';
import 'package:anx_reader/service/tts/tts_service.dart' as tts_svc;
import 'package:anx_reader/widgets/reading_page/widget_title.dart';
import 'package:anx_reader/page/book_player/epub_player.dart';
import 'package:anx_reader/page/settings_page/narrate.dart';
import 'package:anx_reader/widgets/reading_page/more_settings/more_settings.dart';
import 'package:flutter/material.dart';
import 'package:iconsx_plus/iconsx_plus.dart';
import 'dart:async';
import 'package:anx_reader/widgets/common/wanx_ui.dart';

class TtsWidget extends StatefulWidget {
  const TtsWidget({super.key, required this.epubPlayerKey});

  final GlobalKey<EpubPlayerState> epubPlayerKey;

  @override
  State<TtsWidget> createState() => _TtsWidgetState();
}

class _TtsWidgetState extends State<TtsWidget> {
  double volume = TtsHandler().volume;
  double pitch = TtsHandler().pitch;
  double rate = TtsHandler().rate;
  double stopSeconds = 0;
  Timer? stopTimer;

  @override
  void initState() {
    if (TtsHandler().ttsStateNotifier.value != TtsStateEnum.playing) {
      TtsHandler()
          .init(
        widget.epubPlayerKey.currentState!.initTts,
        widget.epubPlayerKey.currentState!.ttsNext,
        widget.epubPlayerKey.currentState!.ttsPrev,
      )
          .then((value) {
        audioHandler.play();
      });
    }

    super.initState();
  }

  @override
  void dispose() {
    super.dispose();
  }

  String _getTtsServiceLabel(BuildContext context) {
    final serviceId = Prefs().ttsService;
    if (serviceId == 'system') {
      return L10n.of(context).ttsTypeSystem;
    }
    return tts_svc.getTtsService(serviceId).getLabel(context);
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<TtsStateEnum>(
      valueListenable: TtsHandler().ttsStateNotifier,
      builder: (context, ttsState, child) {
        Widget volume() {
          return Row(
            children: [
              Text(L10n.of(context).ttsVolume),
              Expanded(
                child: Slider(
                  value: TtsHandler().volume,
                  onChanged: (newVolume) {
                    setState(() {
                      TtsHandler().volume = newVolume;
                    });
                  },
                  min: 0.0,
                  max: 1.0,
                  divisions: 10,
                  label: TtsHandler().volume.toStringAsFixed(1),
                  semanticFormatterCallback: (value) =>
                      '${L10n.of(context).ttsVolume} ${value.toStringAsFixed(1)}',
                ),
              ),
            ],
          );
        }

        Widget pitch() {
          return Row(
            children: [
              Text(L10n.of(context).ttsPitch),
              Expanded(
                child: Slider(
                  value: TtsHandler().pitch,
                  onChanged: (newPitch) {
                    setState(() {
                      TtsHandler().pitch = newPitch;
                    });
                  },
                  min: 0.5,
                  max: 2.0,
                  divisions: 15,
                  label: TtsHandler().pitch.toStringAsFixed(1),
                  semanticFormatterCallback: (value) =>
                      '${L10n.of(context).ttsPitch} ${value.toStringAsFixed(1)}',
                ),
              ),
            ],
          );
        }

        Widget rate() {
          return Row(
            children: [
              Text(L10n.of(context).ttsRate),
              Expanded(
                child: Slider(
                  value: TtsHandler().rate,
                  onChanged: (newRate) {
                    setState(() {
                      TtsHandler().rate = newRate;
                    });
                  },
                  min: 0.0,
                  max: 2.0,
                  divisions: 10,
                  label: TtsHandler().rate.toStringAsFixed(1),
                  semanticFormatterCallback: (value) =>
                      '${L10n.of(context).ttsRate} ${value.toStringAsFixed(1)}',
                ),
              ),
            ],
          );
        }

        Widget sliders() {
          return Padding(
            padding: const EdgeInsets.fromLTRB(WanxSpace.xl20, WanxSpace.xs, WanxSpace.xl20, 0),
            child: Column(
              children: [
                volume(),
                pitch(),
                rate(),
                Row(
                  children: [
                    Text(L10n.of(context).ttsType),
                    const Spacer(),
                    Semantics(
                      button: true,
                      label: '${L10n.of(context).ttsType} '
                          '${_getTtsServiceLabel(context)}',
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(
                            minHeight: WanxSpace.xxl + WanxSpace.md),
                        child: GestureDetector(
                      onTap: () {
                        showModalBottomSheet(
                          context: context,
                          isScrollControlled: true,
                          showDragHandle: true,
                          builder: (context) {
                            return FractionallySizedBox(
                              heightFactor: 0.7,
                              child: Padding(
                                padding: const EdgeInsets.only(top: WanxSpace.lg),
                                child: const NarrateSettings(),
                              ),
                            );
                          },
                        ).then((_) {
                          // Refresh state if needed when sheet closes
                          setState(() {});
                        });
                      },
                      child: ExcludeSemantics(
                        child: Row(
                        children: [
                          Text(
                            _getTtsServiceLabel(context),
                            maxLines: 1,
                            style: TextStyle(
                              color: Theme.of(context).colorScheme.primary,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          const SizedBox(width: WanxSpace.xs),
                          Icon(
                            Icons.arrow_forward_ios,
                            size: WanxSpace.lg,
                            color: Theme.of(context).colorScheme.primary,
                          ),
                        ],
                        ),
                      ),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          );
        }

        Widget buttons() {
          return Row(
            mainAxisAlignment: MainAxisAlignment.spaceAround,
            children: [
              IconButton(
                tooltip:
                    MaterialLocalizations.of(context).previousPageTooltip,
                onPressed: () async {
                  audioHandler.stop();
                  await widget.epubPlayerKey.currentState!.ttsPrevSection();
                  TtsHandler().playPrevious();
                },
                icon: const Icon(EvaIcons.arrowhead_left),
              ),
              IconButton(
                tooltip: L10n.of(context).pageTurnActionPrev,
                onPressed: () {
                  TtsHandler().playPrevious();
                },
                icon: const Icon(EvaIcons.chevron_left),
              ),
              IconButton(
                tooltip: ttsState == TtsStateEnum.playing
                    ? L10n.of(context).commonPause
                    : L10n.of(context).ttsNarrator,
                onPressed: () async {
                  ttsState == TtsStateEnum.playing
                      ? audioHandler.pause()
                      : audioHandler.play();
                },
                icon: ttsState == TtsStateEnum.playing
                    ? const Icon(EvaIcons.pause_circle_outline)
                    : const Icon(EvaIcons.play_circle_outline),
              ),
              IconButton(
                tooltip: '停止朗读',
                onPressed: () {
                  audioHandler.stop();
                },
                icon: const Icon(EvaIcons.stop_circle_outline),
              ),
              IconButton(
                tooltip: L10n.of(context).pageTurnActionNext,
                onPressed: () {
                  TtsHandler().playNext();
                },
                icon: const Icon(EvaIcons.chevron_right),
              ),
              IconButton(
                tooltip: MaterialLocalizations.of(context).nextPageTooltip,
                onPressed: () async {
                  audioHandler.stop();
                  await widget.epubPlayerKey.currentState!.ttsNextSection();
                  TtsHandler().playNext();
                },
                icon: const Icon(EvaIcons.arrowhead_right),
              ),
            ],
          );
        }

        Widget stopTimerWidget() {
          return Padding(
            padding: const EdgeInsets.fromLTRB(WanxSpace.xl20, WanxSpace.xs, WanxSpace.xl20, 0),
            child: Row(
              children: [
                const Icon(EvaIcons.clock_outline),
                const SizedBox(width: WanxSpace.md),
                Expanded(
                  child: Slider(
                    value: stopSeconds / 60,
                    onChanged: (newValue) {
                      setState(() {
                        stopSeconds = newValue * 60;
                        stopTimer?.cancel();

                        if (stopSeconds > 0) {
                          stopTimer = Timer.periodic(
                            const Duration(seconds: 5),
                            (timer) {
                              if (stopSeconds > 5) {
                                stopSeconds -= 5;
                                if (mounted) {
                                  setState(() {});
                                }
                                return;
                              } else {
                                TtsHandler().stop();
                                stopSeconds = 0;
                                timer.cancel();
                                if (mounted) {
                                  setState(() {});
                                }
                              }
                            },
                          );
                        }
                      });
                    },
                    min: 0.0,
                    max: 60.0,
                    label: L10n.of(context)
                        .commonMinutesFull((stopSeconds / 60).round()),
                    semanticFormatterCallback: (value) =>
                        L10n.of(context).ttsStopAfter(value.round()),
                  ),
                ),
                Text(
                  L10n.of(context).ttsStopAfter((stopSeconds / 60).ceil()),
                ),
              ],
            ),
          );
        }

        return Container(
          padding: const EdgeInsets.symmetric(horizontal: WanxSpace.lg),
          child: Column(
            children: [
              widgetTitle(
                L10n.of(context).ttsNarrator,
                ReadingSettings.style,
              ),
              buttons(),
              const Divider(),
              stopTimerWidget(),
              sliders(),
            ],
          ),
        );
      },
    );
  }
}
