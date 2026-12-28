import 'package:anx_reader/models/statistic_data_model.dart';
import 'package:anx_reader/providers/book_daily_reading_provider.dart';
import 'package:anx_reader/providers/statistic_data.dart';
import 'package:anx_reader/utils/date/convert_seconds.dart';
import 'package:anx_reader/widgets/bookshelf/book_cover.dart';
import 'package:anx_reader/widgets/common/async_skeleton_wrapper.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:anx_reader/widgets/statistic/book_reading_chart.dart';
import 'package:anx_reader/widgets/statistic/dashboard_tiles/dashboard_tile_base.dart';
import 'package:anx_reader/widgets/statistic/dashboard_tiles/dashboard_tile_metadata.dart';
import 'package:anx_reader/widgets/statistic/dashboard_tiles/dashboard_tile_registry.dart';
import 'package:anx_reader/widgets/tips/statistic_tips.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class TopBookTile extends StatisticsDashboardTileBase {
  const TopBookTile();

  @override
  get metadata => StatisticsDashboardTileMetadata(
        type: StatisticsDashboardTileType.topBook,
        title: l10nLocal.tileTopBookTitle,
        description: l10nLocal.tileTopBookDescription,
        columnSpan: 4,
        rowSpan: 2,
        icon: Icons.bookmark_added_outlined,
      );

  @override
  Widget buildCorner(BuildContext context, WidgetRef ref) {
    return cornerIcon(context, Icons.favorite);
  }

  @override
  Widget buildContent(
    BuildContext context,
    WidgetRef ref,
  ) {
    return AsyncSkeletonWrapper(
      asyncValue: ref.watch(statisticDataProvider),
      mock: StatisticDataModel.mock(),
      builder: (statisticData, _) {
        if (statisticData.bookReadingTime.isEmpty) {
          return Center(child: FittedBox(child: StatisticsTips()));
        }
        final entry = statisticData.bookReadingTime.first;
        final book = entry.keys.first;
        final seconds = entry.values.first;

        final TextStyle bookTitleStyle = const TextStyle(
          fontSize: WanxType.title3,
          fontFamily: 'SourceHanSerif',
          fontWeight: FontWeight.bold,
          overflow: TextOverflow.ellipsis,
        );
        final TextStyle bookAuthorStyle = TextStyle(
          fontSize: WanxType.caption1,
          color: Theme.of(context).colorScheme.onSurfaceVariant,
          overflow: TextOverflow.ellipsis,
        );
        final TextStyle bookReadingTimeStyle = const TextStyle(
          fontSize: WanxType.headline,
          fontWeight: FontWeight.bold,
        );

        return Row(
          children: [
            BookCover(
              book: book,
              width: 120,
              radius: WanxRadius.control,
            ),
            const SizedBox(width: WanxSpace.lg),
            Flexible(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(book.title,
                        style: bookTitleStyle,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis),
                    const SizedBox(height: WanxSpace.xs),
                    Row(
                      children: [
                        Expanded(
                          flex: 3,
                          child: Text(book.author, style: bookAuthorStyle),
                        ),
                        Flexible(
                          child: Text(
                              // getReadingTime(context),
                              convertSeconds(seconds),
                              textAlign: TextAlign.end,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: bookReadingTimeStyle),
                        ),
                      ],
                    ),
                    const SizedBox(height: WanxSpace.md),
                    AsyncSkeletonWrapper(
                        asyncValue: ref.watch(
                          bookDailyReadingProvider(bookId: book.id),
                        ),
                        mock: BookDailyReadingData.mock(),
                        builder: (bookReadingData, ready) {
                          return ready
                              ? Expanded(
                                  child: Padding(
                                    padding: const EdgeInsets.all(WanxSpace.lg),
                                    child: BookReadingChart(
                                      cumulativeValues:
                                          bookReadingData.readingTimes,
                                      dailySeconds:
                                          bookReadingData.readingTimes,
                                      dates: bookReadingData.dates,
                                    ),
                                  ),
                                )
                              : const SizedBox.shrink();
                        }),
                  ]),
            ),
          ],
        );
      },
    );
  }
}
