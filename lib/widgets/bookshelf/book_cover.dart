import 'dart:io';
import 'dart:math' as math;

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:flutter/material.dart';

class BookCover extends StatelessWidget {
  const BookCover({
    super.key,
    required this.book,
    this.height,
    this.width,
    this.radius,
  });

  final Book book;
  final double? height;
  final double? width;
  final double? radius;

  @override
  Widget build(BuildContext context) {
    final double effectiveRadius = radius ?? WanxRadius.sm;
    final BorderRadius borderRadius = BorderRadius.circular(effectiveRadius);
    final File file = File(book.coverFullPath);

    Widget child;

    if (file.existsSync()) {
      child = Container(
        decoration: BoxDecoration(
          image: DecorationImage(
            image: FileImage(file),
            fit: BoxFit.cover,
          ),
        ),
      );
    } else {
      // Default cover with responsive text and icon
      child = LayoutBuilder(
        builder: (context, constraints) {
          final coverWidth = constraints.maxWidth;

          // Calculate responsive sizes based on width
          // Placeholder cover text: proportional to the cover,
          // floored at the HIG caption sizes so it never drops
          // below the 11pt minimum on small covers.
          final titleFontSize =
              math.max(WanxType.caption1, coverWidth * 0.12);
          final authorFontSize =
              math.max(WanxType.caption2, coverWidth * 0.08);
          final iconSize = coverWidth * 0.8;
          final padding = coverWidth * 0.08;

          // Tonal placeholder derived from the title hash: stays
          // distinguishable per book without glaring in dark mode
          // (the old fixed light shade200 did).
          final scheme = Theme.of(context).colorScheme;
          final tones = <(Color, Color)>[
            (scheme.primaryContainer, scheme.onPrimaryContainer),
            (scheme.secondaryContainer, scheme.onSecondaryContainer),
            (scheme.tertiaryContainer, scheme.onTertiaryContainer),
            (scheme.surfaceContainerHighest, scheme.onSurfaceVariant),
          ];
          final tone =
              tones[book.title.hashCode.abs() % tones.length];
          final backgroundColor = tone.$1;
          final textColor = tone.$2;

          final showTitle = Prefs().showBookTitleOnDefaultCover;
          final showAuthor = Prefs().showAuthorOnDefaultCover;

          return Container(
            color: backgroundColor,
            child: Stack(
              children: [
                // Text content (title at top, author at bottom)
                if (showTitle || showAuthor)
                  Padding(
                    padding: EdgeInsets.all(padding),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        // Title at top
                        if (showTitle)
                          Text(
                            book.title,
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: titleFontSize,
                              fontWeight: FontWeight.bold,
                              color: textColor,
                              height: 1.2,
                            ),
                          ),
                        const Spacer(),
                        // Author at bottom
                        if (showAuthor)
                          Text(
                            book.author,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: authorFontSize,
                              fontWeight: FontWeight.w400,
                              color: textColor,
                            ),
                          ),
                      ],
                    ),
                  ),
                // Icon at bottom right corner with rotation
                Positioned(
                  right: -padding * 0.8,
                  bottom: -padding * 0.5,
                  child: Transform.rotate(
                    angle: 15 * math.pi / 180, // 15 degrees in radians
                    child: Icon(
                      Icons.book,
                      size: iconSize,
                      color: textColor.withValues(alpha: 0.1),
                    ),
                  ),
                ),
              ],
            ),
          );
        },
      );
    }

    final RoundedSuperellipseBorder borderShape = RoundedSuperellipseBorder(
      borderRadius: borderRadius,
      side: BorderSide(
        width: 0.5,
        color: Theme.of(context).colorScheme.outlineVariant,
      ),
    );

    return ExcludeSemantics(
      child: SizedBox(
      height: height,
      width: width,
      child: DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: ShapeDecoration(
          shape: borderShape,
        ),
        child: ClipRSuperellipse(
          borderRadius: borderRadius,
          child: child,
        ),
      ),
      ),
    );
  }
}
