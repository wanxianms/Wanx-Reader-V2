import 'package:anx_reader/constants/note_annotations.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/utils/time_to_human.dart';
import 'package:anx_reader/widgets/common/container/filled_container.dart';
import 'package:flutter/material.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';

class BookNoteTile extends StatelessWidget {
  const BookNoteTile({
    super.key,
    required this.note,
    this.onTap,
    this.onLongPress,
    this.trailing,
    this.backgroundColor,
    this.margin = const EdgeInsets.only(bottom: WanxSpace.sm),
  });

  final BookNote note;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final Widget? trailing;
  final Color? backgroundColor;
  final EdgeInsetsGeometry margin;

  Icon _buildIcon(Color color) {
    final match = notesType.where((option) => option.type == note.type);
    if (match.isNotEmpty) {
      return Icon(match.first.icon, color: color);
    }
    return Icon(Icons.bookmark, color: color);
  }

  @override
  Widget build(BuildContext context) {
    // Highlight colour is user data (note.color); fall back to the
    // themed secondary label when it cannot be parsed.
    final parsedColor = int.tryParse('0xaa${note.color}');
    final iconColor = parsedColor == null
        ? Theme.of(context).colorScheme.onSurfaceVariant
        : Color(parsedColor);
    final infoStyle = TextStyle(
      fontSize: WanxType.footnote,
      color: Theme.of(context).colorScheme.onSurfaceVariant,
    );

    return Semantics(
      button: onTap != null,
      label: '${note.chapter} ${note.content}',
      onTap: onTap,
      onLongPress: onLongPress,
      child: GestureDetector(
      onTap: onTap,
      onLongPress: onLongPress,
      onSecondaryTap: onLongPress,
      behavior: HitTestBehavior.opaque,
      child: FilledContainer(
        color: backgroundColor,
        padding: const EdgeInsets.all(WanxSpace.sm),
        margin: margin,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(left: WanxSpace.md, right: WanxSpace.md, top: WanxSpace.md),
              child: _buildIcon(iconColor),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    note.content,
                    style: const TextStyle(
                      fontSize: WanxType.callout,
                    ),
                  ),
                  if (note.readerNote != null && note.readerNote!.isNotEmpty)
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const SizedBox(height: WanxSpace.xs),
                        IntrinsicHeight(
                          child: Row(
                            children: [
                              const VerticalDivider(
                                thickness: 3,
                              ),
                              Expanded(
                                child: Text(
                                  note.readerNote!,
                                  style: infoStyle.copyWith(
                                    color: Theme.of(context)
                                        .colorScheme
                                        .onSurfaceVariant,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: WanxSpace.xs),
                      ],
                    ),
                  Divider(
                    indent: WanxSpace.xs,
                    height: WanxSpace.xs,
                    color: Theme.of(context).colorScheme.outlineVariant,
                  ),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Expanded(
                        child: Text(
                          note.chapter,
                          style: infoStyle,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      Text(
                        timeToHuman(note.createTime),
                        style: infoStyle,
                      ),
                    ],
                  ),
                ],
              ),
            ),
            if (trailing != null) trailing!,
          ],
        ),
      ),
      ),
    );
  }
}
