import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/constants/note_annotations.dart';
import 'package:anx_reader/widgets/context_menu/annotation_color_picker_dialog.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/models/book_notes_state.dart';
import 'package:anx_reader/page/reading_page.dart';
import 'package:anx_reader/providers/book_notes.dart';
import 'package:anx_reader/service/book.dart';
import 'package:anx_reader/widgets/book_notes/book_note_tile.dart';
import 'package:anx_reader/widgets/book_share/excerpt_share_service.dart';
import 'package:anx_reader/widgets/delete_confirm.dart';
import 'package:anx_reader/widgets/hint/hint_banner.dart';
import 'package:anx_reader/widgets/tips/notes_tips.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_slidable/flutter_slidable.dart';
import 'package:iconsx_plus/iconsx_plus.dart';
import 'package:sticky_headers/sticky_headers.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';

class BookNotesList extends ConsumerWidget {
  const BookNotesList({
    super.key,
    required this.book,
    required this.reading,
    this.exportNotes,
  });

  final Book book;
  final bool reading;
  final void Function(BuildContext context, Book book, {List<BookNote>? notes})?
      exportNotes;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final notesAsync = ref.watch(bookNotesControllerProvider(book));
    return notesAsync.when(
      data: (state) => _buildContent(context, ref, state),
      loading: () => Padding(
        padding: const EdgeInsets.symmetric(
            vertical: WanxSpace.xxl + WanxSpace.sm),
        child: Center(
          child: Semantics(
            label: L10n.of(context).navBarNotes,
            child: const CircularProgressIndicator(),
          ),
        ),
      ),
      error: (error, stack) => WanxBanner(
        icon: Icons.error_outline,
        message: '$error',
        tone: WanxTone.danger,
      ),
    );
  }

  Widget _buildContent(
      BuildContext context, WidgetRef ref, BookNotesState state) {
    return Column(
      children: [
        StickyHeader(
          header: _header(context, ref, state),
          content: state.visibleNotes.isEmpty
              ? const Column(
                  children: [
                    Divider(),
                    NotesTips(),
                  ],
                )
              : Column(
                  children: [
                    HintBanner(
                      icon: const Icon(Icons.info_outline),
                      hintKey: HintKey.bookNotesOperations,
                      margin: const EdgeInsets.only(bottom: WanxSpace.md),
                      child: Text(L10n.of(context).bookNotesOperationsHint),
                    ),
                    ...state.visibleNotes.map(
                      (bookNote) => _slidableNote(
                        context,
                        ref,
                        bookNote,
                        _bookNoteItem(context, ref, state, bookNote),
                      ),
                    ),
                  ],
                ),
        ),
      ],
    );
  }

  Widget _header(BuildContext context, WidgetRef ref, BookNotesState state) {
    final notifier = ref.read(bookNotesControllerProvider(book).notifier);
    final buttonColor = Theme.of(context).colorScheme.primary;
    if (state.isSelecting) {
      final allSelected =
          state.selectedNoteIds.length == state.visibleNotes.length &&
              state.visibleNotes.isNotEmpty;
      return Row(
        children: [
          IconButton(
            tooltip: L10n.of(context).notesPageViewAllNNotes(
                state.visibleNotes.length),
            isSelected: allSelected,
            onPressed: () {
              if (allSelected) {
                notifier.clearSelection();
              } else {
                notifier.selectAllVisible();
              }
            },
            icon: Icon(
              allSelected ? EvaIcons.checkmark_circle : Icons.circle_outlined,
              color: buttonColor,
            ),
          ),
          const Spacer(),
          DeleteConfirm(
            delete: () async {
              final notesToDelete = List<BookNote>.from(state.selectedNotes);
              await notifier.deleteNotes(notesToDelete);
              if (reading) {
                final player = epubPlayerKey.currentState;
                if (player != null) {
                  for (final note in notesToDelete) {
                    if (note.cfi.isNotEmpty) {
                      player.removeAnnotation(note.cfi);
                    }
                  }
                }
              }
            },
            deleteIcon: Icon(EvaIcons.trash_2, color: buttonColor),
            confirmIcon: Icon(EvaIcons.close_circle,
                color: Theme.of(context).colorScheme.error),
          ),
          if (!reading && exportNotes != null)
            IconButton(
              tooltip: L10n.of(context).notesPageExport,
              onPressed: () {
                final selected = notifier.notesForExport(selectedOnly: true);
                exportNotes!.call(context, book, notes: selected);
              },
              icon: Icon(Icons.ios_share, color: buttonColor),
            ),
        ],
      );
    }

    return Row(
      children: [
        const Spacer(),
        IconButton(
          tooltip: L10n.of(context).notesPageFilterReset,
          onPressed: () => _showFilterSheet(context, ref),
          icon: Icon(
            state.showAllNotes ? EvaIcons.funnel_outline : EvaIcons.funnel,
          ),
        ),
      ],
    );
  }

  void _showFilterSheet(BuildContext context, WidgetRef ref) {
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      useSafeArea: true,
      isScrollControlled: true,
      builder: (context) {
        return Consumer(
          builder: (context, ref, _) {
            final asyncState = ref.watch(bookNotesControllerProvider(book));
            return asyncState.when(
              data: (state) => Padding(
                padding: const EdgeInsets.fromLTRB(WanxSpace.xl20, WanxSpace.md, WanxSpace.xl20, WanxSpace.md),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceAround,
                      children: [
                        _sortButton(
                          context: context,
                          label: L10n.of(context).notesPageSortTime,
                          field: NotesSortField.createdTime,
                          current: state.viewSortMode,
                          onPressed: () => ref
                              .read(bookNotesControllerProvider(book).notifier)
                              .toggleViewSort(NotesSortField.createdTime),
                        ),
                        _sortButton(
                          context: context,
                          label: L10n.of(context).notesPageSortChapter,
                          field: NotesSortField.cfi,
                          current: state.viewSortMode,
                          onPressed: () => ref
                              .read(bookNotesControllerProvider(book).notifier)
                              .toggleViewSort(NotesSortField.cfi),
                        ),
                        const Spacer(),
                      ],
                    ),
                    Row(
                      children: [
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: () => ref
                                .read(
                                  bookNotesControllerProvider(book).notifier,
                                )
                                .toggleShowBookmarks(),
                            icon: Icon(
                              state.showBookmarks
                                  ? EvaIcons.bookmark
                                  : EvaIcons.bookmark_outline,
                              color: Theme.of(context).colorScheme.primary,
                            ),
                            label: Text(L10n.of(context).noteListShowBookmark),
                          ),
                        ),
                      ],
                    ),
                    for (final type in notesType)
                      _filterRow(context, ref, state, type),
                    const Divider(),
                    Row(
                      children: [
                        ElevatedButton(
                          onPressed: () => ref
                              .read(bookNotesControllerProvider(book).notifier)
                              .resetFilters(),
                          child: Text(L10n.of(context).notesPageFilterReset),
                        ),
                        const SizedBox(width: WanxSpace.md),
                        Expanded(
                          child: ElevatedButton(
                            style: ElevatedButton.styleFrom(
                              backgroundColor:
                                  Theme.of(context).colorScheme.primary,
                              foregroundColor:
                                  Theme.of(context).colorScheme.onPrimary,
                            ),
                            onPressed: Navigator.of(context).pop,
                            child: Text(L10n.of(context).notesPageViewAllNNotes(
                                state.visibleNotes.length)),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              loading: () => SizedBox(
                height: WanxSpace.xxl * 5,
                child: Center(
                  child: Semantics(
                    label: L10n.of(context).navBarNotes,
                    child: const CircularProgressIndicator(),
                  ),
                ),
              ),
              error: (error, stack) => WanxBanner(
                icon: Icons.error_outline,
                message: '$error',
                tone: WanxTone.danger,
              ),
            );
          },
        );
      },
    );
  }

  Widget _sortButton({
    required BuildContext context,
    required String label,
    required NotesSortField field,
    required NotesSortMode current,
    required VoidCallback onPressed,
  }) {
    final isActive = current.field == field;

    final buttonChild = Row(
      children: [
        Text(label),
        if (isActive)
          Icon(
            current.direction == SortDirection.asc
                ? EvaIcons.arrow_up
                : EvaIcons.arrow_down,
          ),
      ],
    );

    return Padding(
      padding: const EdgeInsets.all(WanxSpace.sm),
      child: Semantics(
        button: true,
        selected: isActive,
        label: label,
        child: ExcludeSemantics(
          child: isActive
              ? FilledButton(onPressed: onPressed, child: buttonChild)
              : OutlinedButton(onPressed: onPressed, child: buttonChild),
        ),
      ),
    );
  }

  Widget _filterRow(
    BuildContext context,
    WidgetRef ref,
    BookNotesState state,
    NoteTypeOption type,
  ) {
    final notifier = ref.read(bookNotesControllerProvider(book).notifier);

    final colors = state.availableColors;

    Widget colorButton(String color) {
      final normalized = normalizeAnnotationColor(color);
      final key = '${type.type}#$normalized';
      final selected = state.enabledTypeColors.contains(key);
      return IconButton(
        tooltip: '${type.type} #$normalized',
        isSelected: selected,
        onPressed: () => notifier.toggleTypeColor(type.type, normalized),
        icon: Icon(
          selected ? EvaIcons.checkmark_circle_2 : Icons.circle,
          color: annotationHexToColor(normalized, alpha: 0x99),
        ),
        iconSize: WanxSpace.xxl,
      );
    }

    return Padding(
      padding: const EdgeInsets.all(WanxSpace.sm),
      child: Row(
        children: [
          IconButton(
            tooltip: type.type,
            onPressed: () => notifier.toggleTypeColors(type.type),
            icon: Icon(type.icon),
          ),
          const SizedBox(width: WanxSpace.sm),
          Expanded(
            child: Align(
              alignment: Alignment.centerRight,
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final color in colors) colorButton(color),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _bookNoteItem(
    BuildContext context,
    WidgetRef ref,
    BookNotesState state,
    BookNote bookNote,
  ) {
    final notifier = ref.read(bookNotesControllerProvider(book).notifier);
    return BookNoteTile(
      note: bookNote,
      onTap: () {
        if (state.isSelecting) {
          notifier.toggleSelection(bookNote);
        } else {
          if (reading) {
            epubPlayerKey.currentState?.goToCfi(bookNote.cfi);
          } else {
            pushToReadingPage(ref, context, book, cfi: bookNote.cfi);
          }
        }
      },
      onLongPress: () {
        notifier.toggleSelection(bookNote);
      },
      trailing: state.isSelecting
          ? IconButton(
              tooltip: bookNote.chapter,
              isSelected: state.selectedNoteIds.contains(bookNote.id),
              onPressed: () => notifier.toggleSelection(bookNote),
              icon: Icon(
                state.selectedNoteIds.contains(bookNote.id)
                    ? EvaIcons.checkmark_circle
                    : Icons.circle_outlined,
                color: Theme.of(context).colorScheme.primary,
              ),
            )
          : null,
    );
  }

  Widget _slidableNote(
    BuildContext context,
    WidgetRef ref,
    BookNote bookNote,
    Widget child,
  ) {
    return Slidable(
      key: ValueKey(bookNote.id),
      startActionPane: _actionPane(context, ref, bookNote),
      endActionPane: _actionPane(context, ref, bookNote),
      child: child,
    );
  }

  ActionPane _actionPane(
      BuildContext context, WidgetRef ref, BookNote bookNote) {
    return ActionPane(
      motion: const StretchMotion(),
      children: [
        SlidableAction(
          onPressed: (context) {
            ExcerptShareService.showShareExcerpt(
              context: context,
              bookTitle: book.title,
              author: book.author,
              excerpt: bookNote.content,
              chapter: bookNote.chapter,
            );
          },
          icon: Icons.share,
          label: L10n.of(context).readingPageShareShare,
          backgroundColor: Theme.of(context).scaffoldBackgroundColor,
          foregroundColor: Theme.of(context).colorScheme.onSurface,
        ),
        SlidableAction(
          onPressed: (context) => _editBookNote(context, ref, bookNote),
          icon: Icons.edit,
          label: L10n.of(context).commonEdit,
          backgroundColor: Theme.of(context).scaffoldBackgroundColor,
          foregroundColor: Theme.of(context).colorScheme.onSurface,
        ),
      ],
    );
  }

  void _editBookNote(BuildContext context, WidgetRef ref, BookNote bookNote) {
    String currentType = bookNote.type;
    String currentColor = bookNote.color;
    String? currentNote = bookNote.readerNote;
    String currentContent = bookNote.content;
    bool isEditingContent = false;

    final noteController = TextEditingController(text: currentNote);
    final contentController = TextEditingController(text: currentContent);

    showDialog(
      context: context,
      builder: (context) {
        return StatefulBuilder(
          builder: (context, setState) {
            return AlertDialog(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(WanxRadius.xl),
              ),
              title: Text(L10n.of(context).commonEdit),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(top: WanxSpace.sm, bottom: WanxSpace.lg),
                      child: isEditingContent
                          ? TextField(
                              controller: contentController,
                              decoration: InputDecoration(
                                border: const OutlineInputBorder(),
                                hintText:
                                    L10n.of(context).contextMenuAddNoteTips,
                              ),
                              maxLines: 3,
                            )
                          : Semantics(
                              button: true,
                              label: L10n.of(context).commonEdit,
                              onTap: () {
                                setState(() {
                                  isEditingContent = true;
                                });
                              },
                              child: GestureDetector(
                                onTap: () {
                                  setState(() {
                                    isEditingContent = true;
                                  });
                                },
                                child: ConstrainedBox(
                                  constraints: const BoxConstraints(
                                      minHeight:
                                          WanxSpace.xxl + WanxSpace.md),
                                  child: Text(
                                    bookNote.content,
                                    style: const TextStyle(
                                      fontSize: WanxType.callout,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                    ),
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: [
                          Row(
                            children: notesType.map((type) {
                              return IconButton(
                                tooltip: type.type,
                                isSelected: currentType == type.type,
                                icon: Icon(
                                  type.icon,
                                  color: currentType == type.type
                                      ? Theme.of(context).colorScheme.primary
                                      : Theme.of(context)
                                          .colorScheme
                                          .onSurfaceVariant,
                                ),
                                onPressed: () {
                                  setState(() {
                                    currentType = type.type;
                                  });
                                },
                              );
                            }).toList(),
                          ),
                          Builder(
                            builder: (context) {
                              final normalizedCurrent =
                                  normalizeAnnotationColor(currentColor);
                              final presetColors = Prefs().annotationColors;
                              final editColors = [
                                ...presetColors,
                                if (!presetColors.contains(normalizedCurrent))
                                  normalizedCurrent,
                              ];
                              return Wrap(
                                spacing: 0,
                                runSpacing: WanxSpace.xs,
                                children: [
                                  ...editColors.map((color) {
                                    return IconButton(
                                      tooltip: '#$color',
                                      isSelected: normalizedCurrent == color,
                                      icon: Icon(
                                        normalizedCurrent == color
                                            ? EvaIcons.checkmark_circle_2
                                            : Icons.circle,
                                        color: annotationHexToColor(color,
                                            alpha: 0x99),
                                        size: WanxSpace.xxl,
                                      ),
                                      onPressed: () {
                                        setState(() {
                                          currentColor = color;
                                        });
                                      },
                                    );
                                  }),
                                  IconButton(
                                    tooltip:
                                        L10n.of(context).readingPageTheme,
                                    icon: const Icon(Icons.palette_outlined),
                                    onPressed: () async {
                                      final result =
                                          await showAnnotationColorPickerDialog(
                                        context: context,
                                        initialColor: annotationHexToColor(
                                            normalizedCurrent),
                                        onPresetsChanged: () {
                                          if (context.mounted) setState(() {});
                                        },
                                      );
                                      if (context.mounted && result != null) {
                                        if (result.saveAsPreset) {
                                          Prefs().addAnnotationColor(
                                              result.hexColor);
                                        }
                                        setState(() {
                                          currentColor = result.hexColor;
                                        });
                                      }
                                    },
                                  ),
                                ],
                              );
                            },
                          ),
                        ],
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.only(top: WanxSpace.sm),
                      child: TextField(
                        controller: noteController,
                        decoration: InputDecoration(
                          border: const OutlineInputBorder(),
                          hintText: L10n.of(context).contextMenuAddNoteTips,
                        ),
                        maxLines: 3,
                      ),
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: Text(L10n.of(context).commonCancel),
                ),
                FilledButton(
                  onPressed: () async {
                    final updatedNote = BookNote(
                      id: bookNote.id,
                      bookId: bookNote.bookId,
                      content: contentController.text.trim(),
                      cfi: bookNote.cfi,
                      chapter: bookNote.chapter,
                      type: currentType,
                      color: currentColor,
                      readerNote: noteController.text.trim(),
                      createTime: bookNote.createTime,
                      updateTime: DateTime.now(),
                    );
                    Navigator.of(context).pop();
                    await ref
                        .read(bookNotesControllerProvider(book).notifier)
                        .updateNote(updatedNote);
                  },
                  child: Text(L10n.of(context).commonSave),
                ),
              ],
            );
          },
        );
      },
    );
  }
}
