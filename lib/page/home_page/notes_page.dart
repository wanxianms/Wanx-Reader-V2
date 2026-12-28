import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/book_notes_page.dart';
import 'package:anx_reader/providers/notes_page_current_book.dart';
import 'package:anx_reader/providers/notes_statistics.dart';
import 'package:anx_reader/utils/date/convert_seconds.dart';
import 'package:anx_reader/widgets/bookshelf/book_cover.dart';
import 'package:anx_reader/widgets/common/container/filled_container.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:anx_reader/widgets/highlight_digit.dart';
import 'package:anx_reader/widgets/tips/notes_tips.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class NotesPage extends ConsumerStatefulWidget {
  const NotesPage({super.key, this.controller});

  final ScrollController? controller;

  @override
  ConsumerState<NotesPage> createState() => _NotesPageState();
}

class _NotesPageState extends ConsumerState<NotesPage> {
  late final ScrollController _scrollController =
      widget.controller ?? ScrollController();

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      bottom: false,
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (constraints.maxWidth > 600) {
            return Row(
              children: [
                Expanded(
                  flex: 1,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      notesStatistic(),
                      bookNotesList(false),
                    ],
                  ),
                ),
                const VerticalDivider(thickness: 1, width: 1),
                const Expanded(
                  flex: 2,
                  child: NotesDetail(),
                ),
              ],
            );
          } else {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                notesStatistic(),
                bookNotesList(true),
              ],
            );
          }
        },
      ),
    );
  }

  Widget notesStatistic() {
    final notesStats = ref.watch(notesStatisticsProvider);

    TextStyle digitStyle = const TextStyle(
      fontSize: WanxType.title2,
      fontWeight: FontWeight.bold,
    );
    TextStyle textStyle =
        const TextStyle(fontSize: WanxType.headline, fontFamily: 'SourceHanSerif');

    return notesStats.when(
      data: (data) {
        return SafeArea(
          bottom: false,
          child: Padding(
            padding: const EdgeInsets.all(WanxSpace.md),
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              highlightDigit(
                context,
                L10n.of(context).notesNotesAcross(data['numberOfNotes']!),
                textStyle,
                digitStyle,
              ),
              highlightDigit(
                context,
                L10n.of(context).notesBooks(data['numberOfBooks']!),
                textStyle,
                digitStyle,
              ),
            ]),
          ),
        );
      },
      loading: () => const WanxStateView(
        icon: Icons.hourglass_top_outlined,
        title: '正在加载笔记统计…',
        compact: true,
      ),
      error: (error, stack) => WanxStateView(
        icon: Icons.error_outline,
        title: '笔记统计加载失败',
        message: '$error',
        tone: WanxTone.danger,
        compact: true,
      ),
    );
  }

  Widget bookNotesList(bool isMobile) {
    final bookIdAndNotes = ref.watch(bookIdAndNotesProvider);

    return bookIdAndNotes.when(
      data: (data) {
        return data.isEmpty
            ? const Expanded(child: Center(child: NotesTips()))
            : Expanded(
                child: ListView.builder(
                    padding: EdgeInsets.only(bottom: WanxSpace.xxl + WanxSpace.xxl + WanxSpace.lg),
                    controller: _scrollController,
                    itemCount: data.length,
                    itemBuilder: (context, index) {
                      return bookNotesItem(
                        book: data[index]['book']!,
                        numberOfNotes: data[index]['numberOfNotes']!,
                        isMobile: isMobile,
                        readingTime: data[index]['readingTime']!,
                      );
                    }),
              );
      },
      loading: () => const Expanded(
        child: WanxStateView(
          icon: Icons.hourglass_top_outlined,
          title: '正在加载笔记…',
        ),
      ),
      error: (error, stack) => Expanded(
        child: WanxStateView(
          icon: Icons.error_outline,
          title: '笔记加载失败',
          message: '$error',
          tone: WanxTone.danger,
        ),
      ),
    );
  }

  Widget bookNotesItem({
    required Book book,
    required int numberOfNotes,
    required bool isMobile,
    required int readingTime,
  }) {
    TextStyle digitStyle = const TextStyle(
      fontSize: WanxType.title1,
      fontWeight: FontWeight.bold,
    );
    TextStyle textStyle = const TextStyle(
      fontSize: WanxType.title3,
    );
    TextStyle titleStyle = const TextStyle(
      overflow: TextOverflow.ellipsis,
      fontSize: WanxType.headline,
      fontFamily: 'SourceHanSerif',
      fontWeight: FontWeight.bold,
    );
    TextStyle readingTimeStyle = TextStyle(
      fontSize: WanxType.subhead,
      color: Theme.of(context).colorScheme.onSurfaceVariant,
    );
    void openNotes() {
        if (isMobile) {
          Navigator.push(
            context,
            MaterialPageRoute(
                builder: (context) => BookNotesPage(
                      book: book,
                      numberOfNotes: numberOfNotes,
                      isMobile: true,
                    )),
          );
        } else {
          ref
              .read(notesPageCurrentBookProvider.notifier)
              .setData(book, numberOfNotes);
        }
    }

    return Semantics(
      button: true,
      label: '${book.title}，$numberOfNotes 条笔记',
      onTap: openNotes,
      child: ExcludeSemantics(
        child: GestureDetector(
          onTap: openNotes,
          child: FilledContainer(
        margin: const EdgeInsets.only(top: WanxSpace.sm, left: WanxSpace.lg, right: WanxSpace.lg),
        padding: const EdgeInsets.all(WanxSpace.sm),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Expanded(
              flex: 3,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  highlightDigit(
                    context,
                    L10n.of(context).notesNotes(numberOfNotes),
                    textStyle,
                    digitStyle,
                  ),
                  const SizedBox(height: WanxSpace.sm),
                  Text(book.title, style: titleStyle, maxLines: 2),
                  const SizedBox(height: WanxSpace.xl20),
                  // Reading time
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        Icon(Icons.access_time, size: WanxIconSize.xs, color: Theme.of(context).colorScheme.onSurfaceVariant),
                        const SizedBox(width: WanxSpace.xs),
                        Text(
                          convertSeconds(readingTime),
                          style: readingTimeStyle,
                        ),
                        Text(" | ", style: readingTimeStyle),
                        Icon(Icons.bar_chart, size: WanxIconSize.xs, color: Theme.of(context).colorScheme.onSurfaceVariant),
                        const SizedBox(width: WanxSpace.xs),
                        Text(
                          '${(book.readingPercentage * 100).toStringAsFixed(1)}%',
                          style: readingTimeStyle,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            // Expanded(child: SizedBox()),
            Hero(
              tag: isMobile
                  ? book.coverFullPath
                  : '${book.coverFullPath}notMobile',
              child: BookCover(
                book: book,
                height: 130,
                width: 90,
                radius: WanxRadius.xl,
              ),
            ),
          ],
        ),
          ),
        ),
      ),
    );
  }
}

class NotesDetail extends ConsumerWidget {
  const NotesDetail({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return ref.watch(notesPageCurrentBookProvider).when(
          data: (current) {
            return BookNotesPage(
                isMobile: false,
                book: current.book,
                numberOfNotes: current.numberOfNotes);
          },
          loading: () => const WanxStateView(
            icon: Icons.hourglass_top_outlined,
            title: '正在加载笔记…',
          ),
          error: (error, stack) => WanxStateView(
            icon: Icons.error_outline,
            title: '笔记加载失败',
            message: '$error',
            tone: WanxTone.danger,
          ),
        );
  }
}
