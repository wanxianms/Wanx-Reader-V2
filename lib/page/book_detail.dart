import 'package:anx_reader/utils/toast/common.dart';
import 'dart:io';
import 'dart:ui';

import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/reading_time.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/reading_time.dart';
import 'package:anx_reader/models/tag.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/providers/book_list.dart';
import 'package:anx_reader/providers/tags.dart';
import 'package:anx_reader/service/book.dart';
import 'package:anx_reader/utils/date/convert_seconds.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/utils/color/hash_color.dart';
import 'package:anx_reader/widgets/bookshelf/book_cover.dart';
import 'package:anx_reader/widgets/common/async_skeleton_wrapper.dart';
import 'package:anx_reader/widgets/common/container/filled_container.dart';
import 'package:anx_reader/widgets/common/color_picker_sheet.dart';
import 'package:anx_reader/widgets/common/tag_chip.dart';
import 'package:anx_reader/widgets/highlight_digit.dart';
import 'package:anx_reader/widgets/hint/hint_banner.dart';
import 'package:file_picker/file_picker.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_rating_bar/flutter_rating_bar.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as path;

class BookDetail extends ConsumerStatefulWidget {
  const BookDetail({super.key, required this.book});

  final Book book;

  @override
  ConsumerState<BookDetail> createState() => _BookDetailState();
}

class _BookDetailState extends ConsumerState<BookDetail> {
  late double rating;
  bool isEditing = false;
  late Book _book;
  bool _isCollapsed = false;
  final TextEditingController _newTagController = TextEditingController();
  Color? _pendingTagColor;

  String get _bookFileFormat {
    final extension = path.extension(_book.filePath).replaceFirst('.', '');
    if (extension.isEmpty) {
      return '-';
    }
    return extension.toUpperCase();
  }

  @override
  void initState() {
    super.initState();
    rating = widget.book.rating;
    _book = widget.book;
  }

  @override
  void dispose() {
    _newTagController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    Widget buildBackground() {
      var bg = ShaderMask(
        shaderCallback: (rect) {
          return LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              Theme.of(context).colorScheme.surface.withAlpha(200),
              Theme.of(context).colorScheme.surface.withAlpha(150),
              Theme.of(context).colorScheme.surface.withAlpha(10),
            ],
          ).createShader(
            Rect.fromLTRB(0, 0, rect.width, rect.height),
          );
        },
        blendMode: BlendMode.dstATop,
        child: BookCover(
          book: _book,
          height: MediaQuery.of(context).size.height * 0.8,
          width: MediaQuery.of(context).size.width,
        ),
      );
      return Transform.scale(
        scale: 1.1,
        child: ImageFiltered(
          imageFilter: ImageFilter.blur(sigmaX: 10.0, sigmaY: 10.0),
          child: bg,
        ),
      );
    }

    Widget buildBookBaseDetail(double width) {
      TextStyle bookTitleStyle = TextStyle(
        fontSize: WanxType.title2,
        height: WanxType.leadingTitle2,
        fontFamily: 'SourceHanSerif',
        fontWeight: FontWeight.bold,
        color: Theme.of(context).colorScheme.onSurface,
      );
      TextStyle bookAuthorStyle = TextStyle(
        fontSize: WanxType.subhead,
        height: WanxType.leadingSubhead,
        fontFamily: 'SourceHanSerif',
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      );
      double top = 60;

      Future<void> pickCover() async {
        if (!isEditing) {
          return;
        }

        FilePickerResult? result;
        try {
          result = await FilePicker.platform.pickFiles(
            type: FileType.image,
            allowMultiple: false,
          );
        } catch (e) {
          if (!context.mounted) return;
          AnxToast.show(
              L10n.of(context).filePickerFailed(e.toString()));
          return;
        }

        if (result == null) {
          return;
        }

        File image = File(result.files.single.path!);

        AnxLog.info('BookDetail: Image path: ${image.path}');
        // Delete the existing cover image file
        final File oldCoverImageFile =
            File(widget.book.coverFullPath);
        if (await oldCoverImageFile.exists()) {
          await oldCoverImageFile.delete();
        }

        String oldName = widget.book.coverPath
            .split('-')
            .sublist(0, widget.book.coverPath.split('-').length - 1)
            .join('');
        if (!oldName.startsWith('cover/')) {
          oldName = 'cover/$oldName';
        }

        String newPath =
            '$oldName-${DateTime.now().millisecondsSinceEpoch.toString()}.png'
                .trim();

        AnxLog.info('BookDetail: New path: $newPath');
        String newFullPath = getBasePath(newPath);

        final File newCoverImageFile = File(newFullPath);
        await newCoverImageFile
            .writeAsBytes(await image.readAsBytes());
        widget.book.coverPath = newPath;

        setState(() {
          widget.book.coverPath = newPath;
          bookDao.updateBook(widget.book);
          Sync().syncData(SyncDirection.upload, ref,
              trigger: SyncTrigger.auto);
          ref.read(bookListProvider.notifier).refresh();
        });
      }

      return SizedBox(
        height: 280 + top,
        child: Stack(
          children: [
            // background card
            Positioned(
              left: 0,
              top: 150 + top,
              child: SizedBox(
                  height: 120,
                  width: width,
                  child: FilledContainer(
                    margin: const EdgeInsets.only(bottom: WanxSpace.xs),
                    child: Row(
                      children: [
                        const Spacer(),
                        // progress ring
                        Semantics(
                          label:
                              '${L10n.of(context).bookshelfProgress} ${(widget.book.readingPercentage * 100).toStringAsFixed(0)}%',
                          child: ExcludeSemantics(
                            child: Stack(
                              children: [
                                Container(
                              padding: const EdgeInsets.all(WanxSpace.xl20),
                              width: 100,
                              height: 100,
                              child: CircularProgressIndicator(
                                value: widget.book.readingPercentage,
                                strokeWidth: 6,
                                backgroundColor:
                                    Theme.of(context)
                                        .colorScheme
                                        .surfaceContainerHighest,
                                valueColor: AlwaysStoppedAnimation<Color>(
                                    Theme.of(context).colorScheme.primary),
                              ),
                            ),
                                Positioned.fill(
                                  child: Center(
                                    child: Text(
                                      "${(widget.book.readingPercentage * 100).toStringAsFixed(0)}%",
                                      style: const TextStyle(
                                        fontSize: WanxType.subhead,
                                        fontWeight: FontWeight.bold,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  )),
            ),
            // book cover
            Positioned(
              left: 20,
              top: 0 + top,
              child: Semantics(
                button: isEditing,
                enabled: isEditing,
                label:
                    '${L10n.of(context).settingsBookshelfCover}：${widget.book.title}',
                hint: isEditing ? L10n.of(context).bookDetailEdit : null,
                onTap: isEditing ? pickCover : null,
                child: ExcludeSemantics(
                  child: GestureDetector(
                    onTap: pickCover,
                    child: Container(
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(WanxRadius.control),
                    boxShadow: [
                      // Set the shadow
                      BoxShadow(
                        color: Theme.of(context)
                            .colorScheme
                            .onSurface
                            .withAlpha(64),
                        spreadRadius: 6,
                        blurRadius: 30,
                        offset: const Offset(0, 3),
                      ),
                    ],
                  ),
                      child: Hero(
                        tag: widget.book.coverFullPath,
                        child: BookCover(
                            book: widget.book, height: 230, width: 160),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            // rating bar
            Positioned(
              left: WanxSpace.xl20,
              top: 240 + top,
              child: Semantics(
                slider: true,
                label: '评分',
                value: '$rating / 5',
                increasedValue: '${(rating + 0.5).clamp(0.0, 5.0)} / 5',
                decreasedValue: '${(rating - 0.5).clamp(0.0, 5.0)} / 5',
                onIncrease: rating >= 5
                    ? null
                    : () => setState(() {
                          rating = (rating + 0.5).clamp(0.0, 5.0);
                          updateBookRating(widget.book, rating);
                        }),
                onDecrease: rating <= 0
                    ? null
                    : () => setState(() {
                          rating = (rating - 0.5).clamp(0.0, 5.0);
                          updateBookRating(widget.book, rating);
                        }),
                child: ExcludeSemantics(
                  child: RatingBar.builder(
                    initialRating: rating,
                    minRating: 0,
                    direction: Axis.horizontal,
                    allowHalfRating: true,
                    itemCount: 5,
                    // 28dp star + 8dp each side = 44dp touch target.
                    itemSize: WanxIconSize.lg,
                    itemPadding:
                        const EdgeInsets.symmetric(horizontal: WanxSpace.sm),
                    itemBuilder: (context, _) => Icon(
                      Icons.star,
                      color: WanxTone.warning
                          .foreground(Theme.of(context).colorScheme),
                    ),
                    onRatingUpdate: (rating) {
                      setState(() {
                        this.rating = rating;
                        updateBookRating(widget.book, rating);
                      });
                    },
                  ),
                ),
              ),
            ),
            // book title and author
            Positioned(
              left: 190,
              right: 0,
              top: 5 + top,
              child: SizedBox(
                height: 140,
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      TextFormField(
                        autofocus: isEditing,
                        initialValue: widget.book.title,
                        enabled: isEditing,
                        style: bookTitleStyle,
                        maxLines: null,
                        minLines: 1,
                        decoration: const InputDecoration(
                          border: InputBorder.none,
                          filled: false,
                          isCollapsed: true,
                          contentPadding: EdgeInsets.zero,
                        ),
                        onChanged: (value) {
                          widget.book.title = value.replaceAll('\n', ' ');
                        },
                      ),
                      const SizedBox(height: WanxSpace.xs),
                      TextFormField(
                        initialValue: widget.book.author,
                        enabled: isEditing,
                        style: bookAuthorStyle,
                        maxLines: null,
                        minLines: 1,
                        decoration: const InputDecoration(
                          border: InputBorder.none,
                          filled: false,
                          isCollapsed: true,
                          contentPadding: EdgeInsets.zero,
                        ),
                        onChanged: (value) {
                          widget.book.author = value;
                        },
                      ),
                      if ((widget.book.description ?? '')
                          .trim()
                          .isNotEmpty) ...[
                        const SizedBox(height: WanxSpace.sm),
                        Text(
                          widget.book.description!.trim(),
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: WanxType.footnote,
                            height: WanxType.leadingFootnote,
                            color:
                                Theme.of(context).colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      );
    }

    Widget buildEditButton() {
      return Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Flexible(
            child: HintBanner(
              hintKey: HintKey.editBookDetails,
              margin: const EdgeInsets.only(right: WanxSpace.md),
              child: Text(L10n.of(context).bookDetailEditHint),
            ),
          ),
          // const Spacer(),
          isEditing
              ? OutlinedButton(
                  child: Row(
                    children: [
                      const Icon(Icons.save),
                      const SizedBox(width: WanxSpace.xs),
                      Text(L10n.of(context).bookDetailSave),
                    ],
                  ),
                  onPressed: () {
                    setState(() {
                      isEditing = false;
                      bookDao.updateBook(widget.book);
                      Sync().syncData(SyncDirection.upload, ref,
                          trigger: SyncTrigger.manual);
                      ref.read(bookListProvider.notifier).refresh();
                    });
                  },
                )
              : OutlinedButton(
                  child: Row(
                    children: [
                      const Icon(Icons.edit),
                      const SizedBox(width: WanxSpace.xs),
                      Text(L10n.of(context).bookDetailEdit),
                    ],
                  ),
                  onPressed: () {
                    setState(() {
                      isEditing = true;
                    });
                  }),
        ],
      );
    }

    Widget buildBookStatistics() {
      Widget buildNthBooksItem() {
        TextStyle textStyle = TextStyle(
          fontSize: WanxType.subhead,
          color: Theme.of(context).colorScheme.onSurfaceVariant,
        );
        TextStyle digitStyle = const TextStyle(
          fontSize: WanxType.title1,
          fontWeight: FontWeight.bold,
        );

        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: WanxSpace.sm),
          child: highlightDigit(
              context,
              L10n.of(context).bookDetailNthBook(widget.book.id),
              textStyle,
              digitStyle),
        );
      }

      Widget buildRankItem() {
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: WanxSpace.sm),
          child: RichText(
            text: TextSpan(
              children: [
                TextSpan(
                  text: rating.toString(),
                  style: TextStyle(
                    fontSize: WanxType.title1,
                    fontWeight: FontWeight.bold,
                    color: Theme.of(context).colorScheme.onSurface,
                  ),
                ),
                TextSpan(
                  text: ' / 5',
                  style: TextStyle(
                    fontSize: WanxType.subhead,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        );
      }

      Widget buildReadingTimeItem() {
        TextStyle digitStyle = TextStyle(
          fontSize: WanxType.title1,
          fontWeight: FontWeight.bold,
          color: Theme.of(context).colorScheme.onSurface,
        );
        TextStyle textStyle = TextStyle(
          fontSize: WanxType.subhead,
          color: Theme.of(context).colorScheme.onSurfaceVariant,
        );
        return FutureBuilder<int>(
          future: readingTimeDao.selectTotalReadingTimeByBookId(widget.book.id),
          builder: (BuildContext context, AsyncSnapshot<int> snapshot) {
            if (snapshot.hasData) {
              int totalReadingTime = snapshot.data!;
              int hours = totalReadingTime ~/ 3600;
              int minutes = totalReadingTime % 3600 ~/ 60;
              return Padding(
                padding: const EdgeInsets.symmetric(horizontal: WanxSpace.sm),
                child: Wrap(
                  alignment: WrapAlignment.center,
                  children: [
                    highlightDigit(
                      context,
                      L10n.of(context).commonHours(hours),
                      textStyle,
                      digitStyle,
                    ),
                    highlightDigit(
                      context,
                      L10n.of(context).commonMinutes(minutes),
                      textStyle,
                      digitStyle,
                    ),
                  ],
                ),
              );
            } else {
              return Padding(
                padding: const EdgeInsets.symmetric(horizontal: WanxSpace.xl20),
                child: Semantics(
                  liveRegion: true,
                  label: '正在加载阅读时长',
                  child: const ExcludeSemantics(
                      child: CircularProgressIndicator()),
                ),
              );
            }
          },
        );
      }

      VerticalDivider verticalDivider = VerticalDivider(
        color: Theme.of(context).colorScheme.outlineVariant,
        thickness: 1,
        indent: WanxSpace.lg,
        endIndent: WanxSpace.lg,
      );

      return ConstrainedBox(
        constraints:
            const BoxConstraints(minHeight: WanxSpace.xxl * 4 + WanxSpace.xs),
        child: SizedBox(
          width: double.infinity,
          child: FilledContainer(
            child: Padding(
              padding: const EdgeInsets.symmetric(
                  horizontal: WanxSpace.xs, vertical: WanxSpace.md),
              child: Row(
                children: [
                  Expanded(child: Center(child: buildNthBooksItem())),
                  verticalDivider,
                  Expanded(child: Center(child: buildRankItem())),
                  verticalDivider,
                  Expanded(child: Center(child: buildReadingTimeItem())),
                ],
              ),
            ),
          ),
        ),
      );
    }

    Widget buildTagEditor() {
      return FilledContainer(
        width: double.infinity,
        margin: const EdgeInsets.symmetric(vertical: WanxSpace.md),
        padding: const EdgeInsets.all(WanxSpace.md),
        child: AsyncSkeletonWrapper(
          asyncValue: ref.watch(bookTagEditorProvider(widget.book.id)),
          builder: (state, _) {
            final notifier =
                ref.read(bookTagEditorProvider(widget.book.id).notifier);
            Future<void> showTagEditDialog(Tag tag) async {
              await TagChip.showEditDialog(
                context: context,
                initialName: tag.name,
                initialColor: tag.color ?? hashColor(tag.name),
                onRename: (newName) async {
                  await ref
                      .read(tagListProvider.notifier)
                      .updateTag(tag.id, newName: newName);
                  ref.read(bookListProvider.notifier).refresh();
                  ref.invalidate(bookTagEditorProvider(widget.book.id));
                },
                onColorChange: (color) async {
                  await ref
                      .read(tagListProvider.notifier)
                      .updateTag(tag.id, color: color);
                  ref.read(bookListProvider.notifier).refresh();
                  ref.invalidate(bookTagEditorProvider(widget.book.id));
                },
                onDelete: () async {
                  await ref.read(tagListProvider.notifier).deleteTag(tag.id);
                  await notifier.detach(tag);
                  ref.read(bookListProvider.notifier).refresh();
                  ref.invalidate(bookTagEditorProvider(widget.book.id));
                },
              );
            }

            Future<void> toggle(Tag tag) async {
              final currentlySelected = state.isAttached(tag.id);
              if (currentlySelected) {
                await notifier.detach(tag);
              } else {
                await notifier.attachExisting(tag);
              }
              ref.read(bookListProvider.notifier).refresh();
            }

            final attachedTags =
                state.tags.where((t) => state.isAttached(t.id)).toList();

            if (!isEditing) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    L10n.of(context).tagsSectionTitle,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: WanxSpace.sm),
                  attachedTags.isEmpty
                      ? Column(
                          children: [
                            HintBanner(
                              margin: const EdgeInsets.symmetric(
                                  vertical: WanxSpace.sm),
                              hintKey: HintKey.addTags,
                              child: Text(L10n.of(context).tagsEditHint),
                            ),
                            Text(L10n.of(context).tagsEmptyHint),
                          ],
                        )
                      : Column(
                          children: [
                            Wrap(
                              spacing: WanxSpace.sm,
                              runSpacing: WanxSpace.sm,
                              children: attachedTags
                                  .map(
                                    (tag) => TagChip(
                                      label: tag.name,
                                      color: tag.color,
                                      selected: true,
                                      dense: true,
                                    ),
                                  )
                                  .toList(),
                            ),
                          ],
                        ),
                ],
              );
            }

            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text(
                      L10n.of(context).tagsSectionTitle,
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    Expanded(
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: [
                          Flexible(
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 180),
                              child: TextField(
                                controller: _newTagController,
                                decoration: InputDecoration(
                                  hintText: L10n.of(context).tagNewPlaceholder,
                                  isDense: true,
                                  contentPadding: const EdgeInsets.symmetric(
                                      horizontal: WanxSpace.md,
                                      vertical: WanxSpace.sm),
                                ),
                                onChanged: (_) {
                                  setState(() {
                                    final text = _newTagController.text.trim();
                                    _pendingTagColor =
                                        text.isEmpty ? null : hashColor(text);
                                  });
                                },
                                onSubmitted: (value) async {
                                  if (value.trim().isEmpty) return;
                                  final color = _pendingTagColor ??
                                      hashColor(value.trim());
                                  await notifier.createAndAttach(
                                    value.trim(),
                                    color: color,
                                  );
                                  ref.read(bookListProvider.notifier).refresh();
                                  _newTagController.clear();
                                  _pendingTagColor = null;
                                  setState(() {});
                                },
                              ),
                            ),
                          ),
                          const SizedBox(width: WanxSpace.sm),
                          Builder(builder: (context) {
                            final currentText = _newTagController.text.trim();
                            final defaultColor = _pendingTagColor ??
                                (currentText.isEmpty
                                    ? hashColor('tag')
                                    : hashColor(currentText));
                            return IconButton(
                              tooltip: L10n.of(context).tagColorTooltip,
                              icon: Icon(Icons.circle, color: defaultColor),
                              onPressed: currentText.isEmpty
                                  ? null
                                  : () async {
                                      final picked = await showRgbColorPicker(
                                        context: context,
                                        initialColor: defaultColor,
                                        allowAlpha: false,
                                      );
                                      if (picked != null) {
                                        setState(() {
                                          _pendingTagColor = picked;
                                        });
                                      }
                                    },
                            );
                          }),
                          const SizedBox(width: WanxSpace.xs),
                          OutlinedButton(
                            onPressed: () async {
                              final value = _newTagController.text.trim();
                              if (value.isEmpty) return;
                              final color =
                                  _pendingTagColor ?? hashColor(value);
                              await notifier.createAndAttach(value,
                                  color: color);
                              ref.read(bookListProvider.notifier).refresh();
                              _newTagController.clear();
                              _pendingTagColor = null;
                              setState(() {});
                            },
                            child: Text(L10n.of(context).tagAddButton),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: WanxSpace.sm),
                if (state.tags.isNotEmpty)
                  HintBanner(
                    margin: const EdgeInsets.symmetric(vertical: WanxSpace.sm),
                    hintKey: HintKey.editOrRemoveTags,
                    child: Text(L10n.of(context).tagsEditOrRemoveHint),
                  ),
                Wrap(
                  spacing: WanxSpace.sm,
                  runSpacing: WanxSpace.sm,
                  children: state.tags
                      .map((tag) => Semantics(
                            button: true,
                            selected: state.isAttached(tag.id),
                            label: tag.name,
                            hint: L10n.of(context).tagsEditOrRemoveHint,
                            onTap: () => toggle(tag),
                            onLongPress: () => showTagEditDialog(tag),
                            child: ExcludeSemantics(
                              child: ConstrainedBox(
                                constraints: const BoxConstraints(
                                    minHeight: kWanxMinTouchTarget),
                                child: Center(
                                  widthFactor: 1,
                                  heightFactor: 1,
                                  child: TagChip(
                                    label: tag.name,
                                    color: tag.color,
                                    selected: state.isAttached(tag.id),
                                    onTap: () => toggle(tag),
                                    onLongPress: () =>
                                        showTagEditDialog(tag),
                                    dense: false,
                                  ),
                                ),
                              ),
                            ),
                          ))
                      .toList(),
                ),
              ],
            );
          },
        ),
      );
    }

    Widget buildMoreDetail() {
      Widget buildReadingDetail() {
        return FutureBuilder<List<ReadingTime>>(
          future: readingTimeDao.selectReadingTimeByBookId(widget.book.id),
          builder: (BuildContext context,
              AsyncSnapshot<List<ReadingTime>> snapshot) {
            if (snapshot.hasData) {
              List<ReadingTime> readingTimes = snapshot.data!;
              return Column(
                children: List.generate(readingTimes.length, (index) {
                  int totalReadingTime = readingTimes[index].readingTime;
                  return Padding(
                    padding:
                        const EdgeInsets.symmetric(vertical: WanxSpace.xs),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            readingTimes[index].dateOnly ??
                                readingTimes[index].date ??
                                '',
                            style: const TextStyle(
                              fontSize: WanxType.subhead,
                            ),
                          ),
                        ),
                        const SizedBox(width: WanxSpace.md),
                        Flexible(
                          child: Text(
                            convertSeconds(totalReadingTime),
                            textAlign: TextAlign.end,
                            style: TextStyle(
                              fontSize: WanxType.subhead,
                              color: Theme.of(context)
                                  .colorScheme
                                  .onSurfaceVariant,
                            ),
                          ),
                        ),
                      ],
                    ),
                  );
                }),
              );
            } else if (snapshot.hasError) {
              return Row(
                children: [
                  Icon(Icons.error_outline,
                      size: WanxIconSize.md,
                      color: Theme.of(context).colorScheme.error),
                  const SizedBox(width: WanxSpace.sm),
                  Expanded(
                    child: Text(
                      '${snapshot.error}',
                      style: TextStyle(
                        fontSize: WanxType.subhead,
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ),
                ],
              );
            } else {
              return Semantics(
                liveRegion: true,
                label: '正在加载阅读记录',
                child: const ExcludeSemantics(
                    child: CircularProgressIndicator()),
              );
            }
          },
        );
      }

      TextStyle textStyle = const TextStyle(
        fontSize: WanxType.subhead,
        fontWeight: FontWeight.bold,
      );
      return SingleChildScrollView(
        child: SizedBox(
            width: double.infinity,
            child: FilledContainer(
              padding: const EdgeInsets.all(WanxSpace.md),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '${L10n.of(context).bookDetailFileFormat}$_bookFileFormat',
                    style: textStyle,
                  ),
                  Text(
                    '${L10n.of(context).bookDetailImportDate}${widget.book.createTime.toString().substring(0, 10)}',
                    style: textStyle,
                  ),
                  Text(
                    '${L10n.of(context).bookDetailLastReadDate}${widget.book.updateTime.toString().substring(0, 10)}',
                    style: textStyle,
                  ),
                  const Divider(),
                  SizedBox(
                    child: buildReadingDetail(),
                  ),
                ],
              ),
            )),
      );
    }

    return Scaffold(
      body: NotificationListener<ScrollNotification>(
        onNotification: (ScrollNotification notification) {
          if (notification is ScrollUpdateNotification) {
            setState(() {
              _isCollapsed = notification.metrics.pixels > 0;
            });
          }
          return false;
        },
        child: Stack(
          children: [
            buildBackground(),
            CustomScrollView(
              slivers: [
                SliverAppBar(
                  expandedHeight: 0,
                  pinned: true,
                  stretch: true,
                  backgroundColor: _isCollapsed
                      ? Theme.of(context).colorScheme.surface.withAlpha(80)
                      : Theme.of(context).colorScheme.surface.withAlpha(0),
                  title: AnimatedOpacity(
                    opacity: _isCollapsed ? 1.0 : 0.0,
                    duration: const Duration(milliseconds: 300),
                    child: Text(
                      widget.book.title,
                      style: const TextStyle(fontSize: WanxType.callout),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  centerTitle: true,
                ),
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.only(
                        left: WanxSpace.xl20,
                        right: WanxSpace.xl20,
                        bottom: WanxSpace.xl20,
                    ),
                    child: LayoutBuilder(
                      builder: (context, constraints) {
                        if (constraints.maxWidth > 600) {
                          return Row(
                            children: [
                              Expanded(
                                flex: 1,
                                child: Column(
                                  children: [
                                    buildBookBaseDetail(
                                        constraints.maxWidth / 2 - WanxSpace.xl20),
                                    buildTagEditor(),
                                    buildEditButton(),
                                    const SizedBox(height: WanxSpace.xs),
                                    buildBookStatistics(),
                                  ],
                                ),
                              ),
                              const SizedBox(width: WanxSpace.xl20),
                              Expanded(
                                flex: 1,
                                child: Padding(
                                  padding: const EdgeInsets.only(
                                      top: WanxSpace.xl20,
                                      bottom: WanxSpace.xl20),
                                  child: buildMoreDetail(),
                                ),
                              ),
                            ],
                          );
                        } else {
                          return Column(
                            children: [
                              buildBookBaseDetail(constraints.maxWidth),
                              buildTagEditor(),
                              buildEditButton(),
                              const SizedBox(height: WanxSpace.xs),
                              buildBookStatistics(),
                              const SizedBox(height: WanxSpace.lg),
                              buildMoreDetail(),
                            ],
                          );
                        }
                      },
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
