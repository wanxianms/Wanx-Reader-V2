import 'package:anx_reader/l10n/generated/L10n.dart';
import 'dart:async';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/search_note_group.dart';
import 'package:anx_reader/providers/search.dart';
import 'package:anx_reader/service/book.dart';
import 'package:anx_reader/utils/error_handler.dart';
import 'package:anx_reader/widgets/book_notes/book_note_tile.dart';
import 'package:anx_reader/widgets/bookshelf/book_item.dart';
import 'package:anx_reader/widgets/common/container/filled_container.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class SearchPage extends ConsumerStatefulWidget {
  const SearchPage({super.key});

  @override
  ConsumerState<SearchPage> createState() => _SearchPageState();
}

class _SearchPageState extends ConsumerState<SearchPage> {
  late final TextEditingController _controller;
  late final FocusNode _focusNode;
  Timer? _debounce;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController();
    _focusNode = FocusNode();
    _controller.addListener(() {
      setState(() {});
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ref.read(searchQueryProvider.notifier).state = '';
      FocusScope.of(context).requestFocus(_focusNode);
    });
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  void _onQueryChanged(String value) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 300), () {
      ref.read(searchQueryProvider.notifier).state = value;
    });
  }

  void _clearQuery() {
    _controller.clear();
    ref.read(searchQueryProvider.notifier).state = '';
  }

  @override
  Widget build(BuildContext context) {
    final query = ref.watch(searchQueryProvider);
    final asyncResult = ref.watch(searchResultProvider);

    var appBar = AppBar(
      forceMaterialTransparency: true,
      titleSpacing: 0,
      title: Padding(
        padding: const EdgeInsets.only(right: WanxSpace.sm),
        child: Semantics(
          textField: true,
          label: L10n.of(context).searchBooksOrNotes,
          child: TextField(
            controller: _controller,
            focusNode: _focusNode,
            decoration: InputDecoration(
              hintText: L10n.of(context).searchBooksOrNotes,
              prefixIcon: const Icon(Icons.search),
              suffixIcon: _controller.text.isEmpty
                  ? null
                  : IconButton(
                      icon: const Icon(Icons.clear),
                      tooltip: MaterialLocalizations.of(context)
                          .deleteButtonTooltip,
                      onPressed: _clearQuery,
                    ),
              border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(WanxRadius.pill)),
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: WanxSpace.md),
            ),
          textInputAction: TextInputAction.search,
          onChanged: _onQueryChanged,
            onSubmitted: (value) {
              _debounce?.cancel();
              ref.read(searchQueryProvider.notifier).state = value;
            },
          ),
        ),
      ),
    );

    return Scaffold(
      appBar: appBar,
      body: asyncResult.when(
        data: (result) {
          if (query.trim().isEmpty) {
            return WanxStateView(
              icon: Icons.search,
              title: L10n.of(context).startTypingToSearch,
            );
          }
          return SingleChildScrollView(
            child: Padding(
              padding: const EdgeInsets.all(WanxSpace.page),
              child: Column(
                spacing: WanxSpace.xl,
                children: [
                  _SearchResult(
                      title: L10n.of(context).books,
                      empty: result.books.isEmpty,
                      child: _SearchBookResult(books: result.books)),
                  _SearchResult(
                      title: L10n.of(context).notes,
                      empty: result.noteGroups.isEmpty,
                      child: _SearchNoteResult(group: result.noteGroups)),
                ],
              ),
            ),
          );
        },
        loading: () => Semantics(
          liveRegion: true,
          label: L10n.of(context).searchBooksOrNotes,
          child: const Center(
            child: ExcludeSemantics(child: CircularProgressIndicator()),
          ),
        ),
        error: (error, stack) {
          return errorHandler(error);
        },
      ),
    );
  }
}

class _SearchResult extends ConsumerWidget {
  const _SearchResult({
    required this.title,
    required this.child,
    required this.empty,
  });

  final String title;
  final Widget child;
  final bool empty;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: Theme.of(context)
              .textTheme
              .titleLarge!
              .copyWith(fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: WanxSpace.sm),
        FilledContainer(
          width: double.infinity,
          padding: const EdgeInsets.all(WanxSpace.md),
          child: empty
              ? Center(
                  child: Padding(
                    padding:
                        const EdgeInsets.symmetric(vertical: WanxSpace.sm),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.search_off,
                            size: WanxIconSize.md,
                            color: Theme.of(context)
                                .colorScheme
                                .onSurfaceVariant),
                        const SizedBox(width: WanxSpace.sm),
                        Flexible(
                          child: Text(
                            L10n.of(context).nothingHere,
                            style: Theme.of(context)
                                .textTheme
                                .bodyMedium
                                ?.copyWith(
                                    color: Theme.of(context)
                                        .colorScheme
                                        .onSurfaceVariant),
                          ),
                        ),
                      ],
                    ),
                  ),
                )
              : child,
        ),
      ],
    );
  }
}

class _SearchBookResult extends ConsumerWidget {
  const _SearchBookResult({required this.books});

  final List<Book> books;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isMany = books.length > 6;
    final manyFactor = isMany ? 2 : 1;

    final coverWidth = Prefs().bookCoverWidth / 1.5;
    final tileHeight = coverWidth * 2.1 + 55;
    final booksSectionHeight = tileHeight * manyFactor + 32;

    return SizedBox(
      height: booksSectionHeight,
      child: GridView.builder(
        scrollDirection: Axis.horizontal,
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: manyFactor,
          mainAxisSpacing: WanxSpace.lg,
          crossAxisSpacing: WanxSpace.lg,
          childAspectRatio: 2.1 / 1,
        ),
        itemBuilder: (context, index) {
          final book = books[index];
          return BookItem(book: book);
        },
        itemCount: books.length,
        physics: const BouncingScrollPhysics(),
        padding: const EdgeInsets.only(bottom: WanxSpace.sm),
      ),
    );
  }
}

class _SearchNoteResult extends ConsumerWidget {
  const _SearchNoteResult({required this.group});

  final List<SearchNoteGroup> group;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Column(spacing: WanxSpace.lg, children: [
      ...group.map((item) => Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                item.book.title,
                style: Theme.of(context).textTheme.titleSmall,
              ),
              SizedBox(height: WanxSpace.xs),
              FilledContainer(
                  radius: WanxRadius.lg,
                  color: Theme.of(context).scaffoldBackgroundColor,
                  child: Column(
                    children: [
                      ...item.notes.map(
                        (note) => Padding(
                          padding: const EdgeInsets.only(bottom: WanxSpace.md),
                          child: BookNoteTile(
                            backgroundColor:
                                Theme.of(context).scaffoldBackgroundColor,
                            note: note,
                            margin: EdgeInsets.zero,
                            onTap: () {
                              pushToReadingPage(ref, context, item.book,
                                  cfi: note.cfi);
                            },
                          ),
                        ),
                      ),
                    ],
                  )),
            ],
          ))
    ]);
  }
}
