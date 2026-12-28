import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/ai/index.dart';
import 'package:anx_reader/service/ai/prompt_generate.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/widgets/markdown/styled_markdown.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:skeletonizer/skeletonizer.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/widgets/ai/tool_step_tile.dart';
import 'package:anx_reader/widgets/ai/tool_tiles/mindmap_step_tile.dart';
import 'package:anx_reader/widgets/ai/tool_tiles/organize_bookshelf_step_tile.dart';
import 'package:anx_reader/widgets/ai/tool_tiles/apply_book_tags_step_tile.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';

class AiStream extends ConsumerStatefulWidget {
  const AiStream({
    super.key,
    required this.prompt,
    this.identifier,
    this.config,
    this.canCopy = true,
    this.regenerate = false,
    this.useAgent = false,
  });

  final PromptTemplatePayload prompt;
  final String? identifier;
  final Map<String, String>? config;
  final bool canCopy;
  final bool regenerate;
  final bool useAgent;

  @override
  AiStreamState createState() => AiStreamState();
}

class AiStreamState extends ConsumerState<AiStream> {
  late Stream<String> stream;

  @override
  void initState() {
    super.initState();
    stream = _createStream(widget.regenerate);
  }

  Stream<String> _createStream(bool regenerate) {
    final messages = widget.prompt.buildMessages();
    return aiGenerateStream(
      messages,
      identifier: widget.identifier,
      config: widget.config,
      regenerate: regenerate,
      useAgent: widget.useAgent,
      ref: ref,
    );
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<String>(
      stream: stream,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return WanxStateView(
            icon: Icons.error_outline,
            title: L10n.of(context).commonError,
            message: snapshot.error.toString(),
            tone: WanxTone.danger,
            compact: true,
          );
        }

        if (!snapshot.hasData) {
          return SizedBox(
              width: 300,
              height: 60,
              child: Skeletonizer.zone(
                child: Bone.multiText(),
              ));
        }

        final l10n = L10n.of(context);
        final data = snapshot.data!;
        final parsed = parseReasoningContent(data);
        final answerWidgets = _buildTimeline(parsed.answerTimeline);
        final reasoningWidgets = _buildTimeline(
          parsed.reasoningTimeline,
          fontSize: WanxType.footnote,
        );
        final isCompleted = snapshot.connectionState == ConnectionState.done;

        return SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (reasoningWidgets.isNotEmpty)
                _buildThinkingPanel(reasoningWidgets),
              if (reasoningWidgets.isNotEmpty && answerWidgets.isNotEmpty)
                const SizedBox(height: WanxSpace.sm),
              if (answerWidgets.isNotEmpty)
                ...answerWidgets
              else if (!isCompleted)
                Skeletonizer.zone(child: Bone.multiText())
              else
                const SizedBox.shrink(),
              if (widget.canCopy)
                Wrap(
                  alignment: WrapAlignment.end,
                  children: [
                    TextButton(
                      onPressed: () {
                        setState(() {
                          stream = _createStream(true);
                        });
                      },
                      child: Text(l10n.aiRegenerate),
                    ),
                    TextButton(
                      onPressed: () {
                        Clipboard.setData(ClipboardData(text: data));
                        AnxToast.show(l10n.notesPageCopied);
                      },
                      child: Text(l10n.commonCopy),
                    ),
                  ],
                ),
            ],
          ),
        );
      },
    );
  }

  List<Widget> _buildTimeline(
    List<ParsedReasoningEntry> timeline, {
    double? fontSize,
  }) {
    final widgets = <Widget>[];
    for (var i = 0; i < timeline.length; i++) {
      final entry = timeline[i];
      switch (entry.type) {
        case ParsedReasoningEntryType.reply:
          if (entry.text != null && entry.text!.trim().isNotEmpty) {
            widgets.add(
              Padding(
                padding: const EdgeInsets.only(bottom: WanxSpace.sm),
                child: StyledMarkdown(
                  data: entry.text!,
                  selectable: true,
                  fontSize: fontSize,
                ),
              ),
            );
          }
          break;
        case ParsedReasoningEntryType.tool:
          if (entry.toolStep != null) {
            widgets.add(
              Padding(
                padding: const EdgeInsets.only(bottom: WanxSpace.sm),
                child: _buildToolTile(entry.toolStep!),
              ),
            );
          }
          break;
      }
      if (i != timeline.length - 1) {
        widgets.add(const SizedBox(height: WanxSpace.xs));
      }
    }
    return widgets;
  }

  Widget _buildThinkingPanel(List<Widget> children) {
    final theme = Theme.of(context);
    final accentColor = theme.colorScheme.onSurfaceVariant;
    final subtleColor = WanxSemantic.secondaryLabel(theme.brightness);
    return Theme(
      data: theme.copyWith(
            dividerColor: theme.colorScheme.surface.withAlpha(0)),
      child: ExpansionTile(
        initiallyExpanded: false,
        tilePadding: EdgeInsets.zero,
        childrenPadding: const EdgeInsets.only(
          left: WanxSpace.xl + WanxSpace.xs,
          top: WanxSpace.xs,
          bottom: WanxSpace.sm),
        shape: const Border(),
        collapsedShape: const Border(),
        iconColor: subtleColor,
        collapsedIconColor: subtleColor,
        leading: Icon(
          Icons.psychology_alt_outlined,
          size: WanxIconSize.xs,
          color: accentColor,
        ),
        title: Text(
          L10n.of(context).aiThinkingHint,
          style: theme.textTheme.bodySmall?.copyWith(
            color: accentColor,
          ),
        ),
        children: [
          Container(
            margin: const EdgeInsets.only(left: WanxSpace.sm),
            padding: const EdgeInsets.only(left: WanxSpace.md),
            decoration: BoxDecoration(
              border: Border(
                left: BorderSide(
                  color: subtleColor.withValues(alpha: 0.55),
                  width: 2,
                ),
              ),
            ),
            child: Opacity(
              opacity: 0.9,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: children,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildToolTile(ParsedToolStep step) {
    if (step.name == 'bookshelf_organize') {
      return OrganizeBookshelfStepTile(step: step);
    }
    if (step.name == 'mindmap_draw') {
      return MindmapStepTile(step: step);
    }
    if (step.name == 'apply_book_tags') {
      return ApplyBookTagsStepTile(step: step);
    }
    return ToolStepTile(step: step);
  }
}
