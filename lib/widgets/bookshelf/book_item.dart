import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/book_sync_status.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/providers/sync_status.dart';
import 'package:anx_reader/service/book.dart';
import 'package:anx_reader/widgets/bookshelf/book_bottom_sheet.dart';
import 'package:anx_reader/widgets/bookshelf/book_cover.dart';
import 'package:anx_reader/widgets/bookshelf/book_sync_status_icon.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class BookItem extends ConsumerWidget {
  const BookItem({
    super.key,
    required this.book,
  });

  final Book book;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    Future<void> handleLongPress(BuildContext context) async {
      showModalBottomSheet(
          context: context,
          builder: (BuildContext context) {
            return BookBottomSheet(book: book);
          });
    }

    BookSyncStatusEnum bookSyncStatus =
        ref.watch(syncStatusProvider).whenOrNull(data: (data) {
              if (data.downloading.contains(book.id)) {
                return BookSyncStatusEnum.downloading;
              } else if (data.uploading.contains(book.id)) {
                return BookSyncStatusEnum.uploading;
              } else if (data.localOnly.contains(book.id)) {
                return BookSyncStatusEnum.localOnly;
              } else if (data.remoteOnly.contains(book.id)) {
                return BookSyncStatusEnum.remoteOnly;
              } else if (data.both.contains(book.id)) {
                return BookSyncStatusEnum.both;
              } else if (data.nonExistent.contains(book.id)) {
                return BookSyncStatusEnum.nonExistent;
              } else {
                return BookSyncStatusEnum.checking;
              }
            }) ??
            BookSyncStatusEnum.checking;

    final theme = Theme.of(context);
    final percent = (book.readingPercentage * 100).round();
    final semanticLabel = '《${book.title}》'
        '${book.author.isEmpty ? '' : '，作者 ${book.author}'}'
        '，已读 $percent%'
        '，更新 ${wanxRelativeTime(book.updateTime)}'
        '，点按打开阅读，长按更多操作';
    return Semantics(
      button: true,
      label: semanticLabel,
      onTap: () => pushToReadingPage(ref, context, book),
      onLongPress: () => handleLongPress(context),
      child: ExcludeSemantics(
        child: GestureDetector(
          onTap: () {
            pushToReadingPage(ref, context, book);
          },
          onLongPress: () {
            handleLongPress(context);
          },
          onSecondaryTap: () {
            handleLongPress(context);
          },
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Hero(
                  tag: book.coverFullPath,
                  child: Container(
                    decoration: BoxDecoration(
                      boxShadow: [
                        if (!Prefs().eInkMode)
                          BoxShadow(
                            color: theme.colorScheme.shadow
                                .withValues(alpha: 0.18),
                            spreadRadius: 2,
                            blurRadius: 10,
                            offset: const Offset(0, 2),
                          ),
                      ],
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: BookCover(book: book),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(height: WanxSpace.sm),
              SizedBox(
                // 72 overflowed with a 2-line title (title 35 + author
                // ~15 + progress ~16 + gaps 7 = ~73, worse at large
                // text scale); Flexible title truncates instead.
                height: 84,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Flexible(
                      child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: Text(
                            book.title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodyMedium?.copyWith(
                              fontWeight: FontWeight.w700,
                              height: 1.25,
                            ),
                          ),
                        ),
                        if (Prefs().webdavStatus)
                          SizedBox(
                            height: WanxSpace.xl20,
                            width: WanxSpace.xl20,
                            child: BookSyncStatusIcon(
                              syncStatus: bookSyncStatus,
                            ),
                          ),
                      ],
                      ),
                    ),
                    const SizedBox(height: WanxSpace.xs),
                    Text(
                      [
                        if (book.author.isNotEmpty) book.author,
                        wanxRelativeTime(book.updateTime),
                      ].join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                        fontSize: WanxType.caption2,
                      ),
                    ),
                    const SizedBox(height: WanxSpace.xs),
                    Row(
                      children: [
                        Expanded(
                          child: WanxProgressBar(
                            value: book.readingPercentage,
                            semanticLabel: '阅读进度',
                            tone: percent >= 100
                                ? WanxTone.success
                                : WanxTone.primary,
                          ),
                        ),
                        const SizedBox(width: WanxSpace.sm),
                        Text(
                          '$percent%',
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
