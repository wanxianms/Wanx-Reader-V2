import 'package:anx_reader/widgets/markdown/selection_control.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:flutter/material.dart';
import 'package:gpt_markdown/gpt_markdown.dart';
import 'package:url_launcher/url_launcher_string.dart';

/// A custom Markdown widget with theme-aware styling.
/// This widget provides better contrast and readability in both light and dark modes,
/// especially for blockquotes and code blocks that appear in AI chat responses.
class StyledMarkdown extends StatelessWidget {
  final String data;
  final bool selectable;
  final double? fontSize;

  const StyledMarkdown({
    super.key,
    required this.data,
    this.selectable = true,
    this.fontSize,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // Floor at Caption 2 (11pt) whatever the caller asked for.
    final baseFontSize = fontSize == null
        ? null
        : fontSize!.clamp(WanxType.caption2, double.infinity).toDouble();
    return SelectableRegion(
      selectionControls: selectionControls(),
      child: GptMarkdown(data,
          followLinkColor: true,
          style: baseFontSize != null
              ? TextStyle(
                  fontSize: baseFontSize,
                  height: WanxType.leadingBody,
                  color: theme.colorScheme.onSurface,
                )
              : theme.textTheme.bodyLarge,
          onLinkTap: (href, text) =>
              launchUrlString(href, mode: LaunchMode.externalApplication),
          linkBuilder: (context, text, url, style) => Text.rich(
                text,
                style: style.copyWith(
                  color: WanxSemantic.accentText(theme.brightness),
                  decoration: TextDecoration.underline,
                ),
              )),
    );
  }
}
