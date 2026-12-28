import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/models/search_result_model.dart';
import 'package:anx_reader/models/toc_item.dart';
import 'package:anx_reader/page/book_player/epub_player.dart';
import 'package:anx_reader/providers/book_toc.dart';
import 'package:anx_reader/providers/toc_search.dart';
import 'package:anx_reader/widgets/common/container/filled_container.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';

class BookToc extends ConsumerStatefulWidget {
  const BookToc({
    super.key,
    required this.epubPlayerKey,
    required this.hideAppBarAndBottomBar,
    required this.closeDrawer,
  });

  final GlobalKey<EpubPlayerState> epubPlayerKey;
  final Function hideAppBarAndBottomBar;
  final VoidCallback closeDrawer;

  @override
  ConsumerState<BookToc> createState() => _BookTocState();
}

class _BookTocState extends ConsumerState<BookToc> {
  final TextEditingController searchBarController = TextEditingController();
  final ScrollController searchResultsScrollController = ScrollController();
  late List<TocItem> tocItems;
  List<_VisibleTocEntry> _visibleItems = const [];
  final Set<String> _expandedItemKeys = {};
  final ItemScrollController _itemScrollController = ItemScrollController();
  final ItemPositionsListener _itemPositionsListener =
      ItemPositionsListener.create();
  String? _lastAutoScrolledHref;
  String? _pendingScrollKey;
  bool _pendingScrollAnimated = false;
  bool _hasRestoredScrollPosition = false;
  // Quick-scroll slider on the right edge of the toc drawer.
  bool _sliderDragging = false;
  double _sliderFraction = 0;
  int _sliderIndex = 0;

  @override
  void initState() {
    super.initState();
    searchBarController.text = ref.read(tocSearchProvider).query ?? '';
    // Add listener to save scroll position
    searchResultsScrollController.addListener(_saveScrollPosition);
  }

  void _saveScrollPosition() {
    if (searchResultsScrollController.hasClients) {
      ref.read(tocSearchProvider.notifier).updateScrollOffset(
            searchResultsScrollController.offset,
          );
    }
  }

  @override
  void dispose() {
    searchBarController.dispose();
    searchResultsScrollController.dispose();
    super.dispose();
  }

  String _keyForItem(TocItem item) => '${item.id}_${item.href}';

  List<TocItem>? _findPath(List<TocItem> items, String href) {
    for (final item in items) {
      if (item.href == href) {
        return [item];
      }
      final nested = _findPath(item.subitems, href);
      if (nested != null) {
        return [item, ...nested];
      }
    }
    return null;
  }

  void _ensureItemVisible(TocItem item, {bool animated = false}) {
    if (!mounted) {
      return;
    }
    final path = _findPath(tocItems, item.href);
    if (path == null) {
      return;
    }

    final keysToExpand = <String>{};
    for (final ancestor in path) {
      if (ancestor.subitems.isNotEmpty) {
        final key = _keyForItem(ancestor);
        if (!_expandedItemKeys.contains(key)) {
          keysToExpand.add(key);
        }
      }
    }

    void scheduleScroll() {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) {
          return;
        }
        final key = _keyForItem(item);
        if (!_itemScrollController.isAttached) {
          _pendingScrollKey = key;
          _pendingScrollAnimated = animated;
          return;
        }
        final index = _visibleItems.indexWhere((entry) => entry.key == key);
        if (index == -1) {
          _pendingScrollKey = key;
          _pendingScrollAnimated = animated;
          return;
        }
        _pendingScrollKey = null;
        _pendingScrollAnimated = false;
        final duration = animated
            ? const Duration(milliseconds: 250)
            : const Duration(milliseconds: 1);
        _itemScrollController.scrollTo(
          index: index,
          duration: duration,
          curve: Curves.easeInOut,
          alignment: 0.0,
        );
      });
    }

    if (keysToExpand.isNotEmpty) {
      setState(() {
        _expandedItemKeys.addAll(keysToExpand);
      });
    }
    scheduleScroll();
  }

  void _scrollToCurrent({bool animated = false}) {
    final currentHref = widget.epubPlayerKey.currentState?.chapterHref ?? '';
    if (currentHref.isEmpty) {
      return;
    }
    final path = _findPath(tocItems, currentHref);
    if (path == null || path.isEmpty) {
      return;
    }
    _ensureItemVisible(path.last, animated: animated);
  }

  /// Slider position (0..1) implied by the currently visible toc
  /// entries: first visible index over the whole list, snapping to 1
  /// once the last entry is fully visible.
  double _fractionFromPositions(
      Iterable<ItemPosition> positions, int count) {
    if (count <= 1 || positions.isEmpty) return 0;
    var firstIndex = count - 1;
    var lastVisible = false;
    for (final position in positions) {
      if (position.index < firstIndex) firstIndex = position.index;
      if (position.index == count - 1 && position.itemTrailingEdge <= 1.01) {
        lastVisible = true;
      }
    }
    if (lastVisible) return 1;
    return (firstIndex / (count - 1)).clamp(0.0, 1.0);
  }

  void _onSliderChanged(double fraction, int count) {
    if (count <= 1) return;
    final index = (fraction * (count - 1)).round().clamp(0, count - 1);
    setState(() {
      _sliderDragging = true;
      _sliderFraction = fraction.clamp(0.0, 1.0);
      _sliderIndex = index;
    });
    if (_itemScrollController.isAttached) {
      _itemScrollController.jumpTo(index: index, alignment: 0.0);
    }
  }

  void _toggleExpanded(TocItem item) {
    final key = _keyForItem(item);
    setState(() {
      if (_expandedItemKeys.contains(key)) {
        _expandedItemKeys.remove(key);
      } else {
        _expandedItemKeys.add(key);
      }
    });
  }

  void _pruneExpandedKeys(List<TocItem> items) {
    final validKeys = <String>{};

    void collect(List<TocItem> children) {
      for (final child in children) {
        final key = _keyForItem(child);
        validKeys.add(key);
        if (child.subitems.isNotEmpty) {
          collect(child.subitems);
        }
      }
    }

    collect(items);
    _expandedItemKeys.removeWhere((key) => !validKeys.contains(key));
  }

  List<_VisibleTocEntry> _buildVisibleItems(List<TocItem> items) {
    final entries = <_VisibleTocEntry>[];

    void visit(List<TocItem> nodes, int depth) {
      for (final node in nodes) {
        final key = _keyForItem(node);
        final isExpanded = _expandedItemKeys.contains(key);
        entries.add(
          _VisibleTocEntry(
            item: node,
            key: key,
            depth: depth,
            isExpanded: isExpanded,
          ),
        );
        if (node.subitems.isNotEmpty && isExpanded) {
          visit(node.subitems, depth + 1);
        }
      }
    }

    visit(items, 0);
    return entries;
  }

  void _fulfillPendingScrollIfPossible() {
    if (!mounted) {
      return;
    }
    final pendingKey = _pendingScrollKey;
    if (pendingKey == null) {
      return;
    }
    if (!_itemScrollController.isAttached) {
      return;
    }

    final index = _visibleItems.indexWhere((entry) => entry.key == pendingKey);
    if (index == -1) {
      return;
    }

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        return;
      }
      if (!_itemScrollController.isAttached) {
        return;
      }
      _pendingScrollKey = null;
      final duration = _pendingScrollAnimated
          ? const Duration(milliseconds: 250)
          : const Duration(milliseconds: 1);
      _pendingScrollAnimated = false;
      _itemScrollController.scrollTo(
        index: index,
        duration: duration,
        curve: Curves.easeInOut,
        alignment: 0.0,
      );
    });
  }

  /// Toc list with a vertical quick-scroll slider on its right edge.
  /// Dragging (or tapping) the slider jumps proportionally through the
  /// visible entries and shows the percentage plus chapter title;
  /// when idle the thumb follows the list position. Only shown for
  /// long tocs, and never in search mode (caller keeps that branch).
  Widget _buildTocWithSlider(BuildContext context,
      {required Widget tocList}) {
    final count = _visibleItems.length;
    if (count <= 15) return tocList;
    final colorScheme = Theme.of(context).colorScheme;
    return Stack(
      children: [
        Row(
          children: [
            Expanded(child: tocList),
            SizedBox(
              // 44pt wide rail so the quick-scroll thumb is tappable.
              width: WanxSpace.xxl + WanxSpace.md,
              child: LayoutBuilder(
                builder: (context, constraints) {
                  return ValueListenableBuilder<Iterable<ItemPosition>>(
                    valueListenable:
                        _itemPositionsListener.itemPositions,
                    builder: (context, positions, _) {
                      final value = _sliderDragging
                          ? _sliderFraction
                          : _fractionFromPositions(positions, count);
                      return Center(
                        child: RotatedBox(
                          // Clockwise: slider minimum at the top.
                          quarterTurns: 1,
                          child: SizedBox(
                            width: constraints.maxHeight,
                            child: SliderTheme(
                              data: SliderTheme.of(context).copyWith(
                                trackHeight: 3,
                                thumbShape: const RoundSliderThumbShape(
                                    enabledThumbRadius: 9),
                                overlayShape: const RoundSliderOverlayShape(
                                    overlayRadius: 18),
                              ),
                              child: Slider(
                                label:
                                    '${(value.clamp(0.0, 1.0) * 100).round()}%',
                                semanticFormatterCallback: (fraction) =>
                                    '${L10n.of(context).readingContents} '
                                    '${(fraction * 100).round()}%',
                                value: value.clamp(0.0, 1.0),
                                onChangeStart: (fraction) =>
                                    _onSliderChanged(fraction, count),
                                onChanged: (fraction) =>
                                    _onSliderChanged(fraction, count),
                                onChangeEnd: (_) {
                                  if (mounted) {
                                    setState(() => _sliderDragging = false);
                                  }
                                },
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                  );
                },
              ),
            ),
          ],
        ),
        if (_sliderDragging && _sliderIndex < count)
          Positioned(
            right: WanxSpace.xxl + WanxSpace.md,
            top: 0,
            bottom: 0,
            child: Center(
              child: Container(
                constraints: const BoxConstraints(maxWidth: 200),
                padding:
                    const EdgeInsets.symmetric(horizontal: WanxSpace.md, vertical: WanxSpace.sm),
                decoration: BoxDecoration(
                  color: colorScheme.inverseSurface,
                  borderRadius: BorderRadius.circular(WanxRadius.control),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${(_sliderFraction * 100).round()}%',
                      style: TextStyle(
                        color: colorScheme.onInverseSurface,
                        fontWeight: FontWeight.bold,
                        fontSize: WanxType.callout,
                      ),
                    ),
                    Text(
                      _visibleItems[_sliderIndex].item.label.trim(),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: colorScheme.onInverseSurface,
                        fontSize: WanxType.footnote,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    tocItems = ref.watch(bookTocProvider);
    _pruneExpandedKeys(tocItems);
    _visibleItems = _buildVisibleItems(tocItems);
    _fulfillPendingScrollIfPossible();
    final tocSearchState = ref.watch(tocSearchProvider);
    final currentQuery = tocSearchState.query ?? '';
    if (searchBarController.text != currentQuery) {
      searchBarController.value = TextEditingValue(
        text: currentQuery,
        selection: TextSelection.collapsed(offset: currentQuery.length),
      );
    }
    final isSearchActive = tocSearchState.isActive;
    final searchResults = tocSearchState.results;
    final showSearchProgress = tocSearchState.isSearching;
    final progressValue = tocSearchState.progress <= 0.0
        ? null
        : tocSearchState.progress.clamp(0.0, 1.0);

    // Restore scroll position when search results are available (only once)
    if (isSearchActive &&
        searchResults.isNotEmpty &&
        !_hasRestoredScrollPosition &&
        tocSearchState.scrollOffset > 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && searchResultsScrollController.hasClients) {
          final targetOffset = tocSearchState.scrollOffset.clamp(
            0.0,
            searchResultsScrollController.position.maxScrollExtent,
          );
          searchResultsScrollController.jumpTo(targetOffset);
          _hasRestoredScrollPosition = true;
        }
      });
    }

    // Reset the flag when search becomes inactive
    if (!isSearchActive && _hasRestoredScrollPosition) {
      _hasRestoredScrollPosition = false;
    }

    final currentHref = widget.epubPlayerKey.currentState?.chapterHref ?? '';
    final currentPath = currentHref.isEmpty
        ? <TocItem>[]
        : (_findPath(tocItems, currentHref) ?? <TocItem>[]);

    if (!isSearchActive &&
        currentHref.isNotEmpty &&
        currentHref != _lastAutoScrolledHref &&
        currentPath.isNotEmpty) {
      _lastAutoScrolledHref = currentHref;
      final target = currentPath.last;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) {
          return;
        }
        _ensureItemVisible(target);
      });
    }

    final selectedKeys = currentPath.map(_keyForItem).toSet();
    final currentState = widget.epubPlayerKey.currentState;
    final currentProgress = currentState == null
        ? ''
        : '${currentState.chapterCurrentPage} / ${currentState.chapterTotalPages}';

    var locatingButton = IconButton(
      icon: const Icon(Icons.my_location),
      tooltip: L10n.of(context).readingContents,
      onPressed: () {
        _scrollToCurrent(animated: true);
      },
    );

    var searchBox = SizedBox(
      height: kWanxMinTouchTarget,
      child: SearchBar(
        controller: searchBarController,
        hintText: L10n.of(context).contextMenuSearch,
        shadowColor: WidgetStatePropertyAll<Color>(
            Theme.of(context).colorScheme.surface.withAlpha(0)),
        padding: const WidgetStatePropertyAll<EdgeInsets>(
            EdgeInsets.symmetric(horizontal: WanxSpace.lg)),
        leading: const Icon(Icons.search),
        trailing: [
          isSearchActive
              ? IconButton(
                  icon: const Icon(Icons.close),
                  tooltip:
                      MaterialLocalizations.of(context).closeButtonTooltip,
                  onPressed: () {
                    searchBarController.clear();
                    widget.epubPlayerKey.currentState?.clearSearch();
                  },
                )
              : const SizedBox(),
        ],
        onSubmitted: (value) {
          final trimmed = value.trim();
          if (trimmed.isEmpty) {
            searchBarController.clear();
            widget.epubPlayerKey.currentState?.clearSearch();
          } else {
            widget.epubPlayerKey.currentState?.search(trimmed);
          }
        },
      ),
    );
    var searchResult = Expanded(
        child: Column(
      children: [
        const SizedBox(height: WanxSpace.sm),
        if (showSearchProgress)
          Semantics(
            label: L10n.of(context).contextMenuSearch,
            value: progressValue == null
                ? null
                : '${(progressValue * 100).round()}%',
            child: ExcludeSemantics(
              child: LinearProgressIndicator(value: progressValue),
            ),
          ),
        Expanded(
          child: searchResults.isEmpty
              ? const SizedBox()
              : ListView.builder(
                  controller: searchResultsScrollController,
                  itemCount: searchResults.length,
                  itemBuilder: (context, index) {
                    return searchResultWidget(
                      searchResult: searchResults[index],
                      hideAppBarAndBottomBar: widget.hideAppBarAndBottomBar,
                      epubPlayerKey: widget.epubPlayerKey,
                      closeDrawer: widget.closeDrawer,
                    );
                  },
                ),
        ),
      ],
    ));
    final columnChildren = <Widget>[
      Row(
        children: [
          Expanded(child: searchBox),
          if (!isSearchActive) locatingButton,
        ],
      ),
    ];

    final tocList = ScrollablePositionedList.builder(
      itemScrollController: _itemScrollController,
    itemPositionsListener: _itemPositionsListener,
    itemCount: _visibleItems.length,
    itemBuilder: (context, index) {
      final entry = _visibleItems[index];
      final tocItem = entry.item;
      final key = entry.key;
      final isSelected = selectedKeys.contains(key);
      final isCurrentLeaf =
          currentHref == tocItem.href && tocItem.subitems.isEmpty;

      return TocItemWidget(
        tocItem: tocItem,
        depth: entry.depth,
        isExpanded: entry.isExpanded,
        isSelected: isSelected,
        showProgress: isCurrentLeaf,
        progressText: currentProgress,
        onToggle: tocItem.subitems.isEmpty
            ? null
            : () => _toggleExpanded(tocItem),
        onTap: () {
          widget.hideAppBarAndBottomBar(false);
          widget.epubPlayerKey.currentState!.goToHref(tocItem.href);
          widget.closeDrawer();
        },
      );
      },
    );
    columnChildren.add(
      isSearchActive
          ? searchResult
          : Expanded(
              child: _buildTocWithSlider(
                context,
                tocList: tocList,
              ),
            ),
    );
    return Column(children: columnChildren);
  }
}

Widget searchResultWidget({
  required SearchResultModel searchResult,
  required Function hideAppBarAndBottomBar,
  required GlobalKey<EpubPlayerState> epubPlayerKey,
  required VoidCallback closeDrawer,
}) {
  bool isExpanded = true;
  TextStyle matchStyle = TextStyle(
    color: Theme.of(navigatorKey.currentContext!).colorScheme.primary,
    fontWeight: FontWeight.bold,
  );
  TextStyle prePostStyle = TextStyle(
    color:
        Theme.of(navigatorKey.currentContext!).colorScheme.onSurfaceVariant,
  );
  return StatefulBuilder(
    builder: (context, setState) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextButton(
            onPressed: () {
              setState(() {
                isExpanded = !isExpanded;
              });
            },
            child: Row(
              children: [
                Flexible(child: Text(searchResult.label)),
                isExpanded
                    ? const Icon(Icons.expand_less)
                    : const Icon(Icons.expand_more),
                // const Spacer(),
                Text(
                  searchResult.subitems.length.toString(),
                  style: TextStyle(
                      color: Theme.of(context).colorScheme.onSurfaceVariant),
                ),
              ],
            ),
          ),
          if (isExpanded)
            for (var subItem in searchResult.subitems)
              FilledContainer(
                margin: EdgeInsets.only(bottom: WanxSpace.xs),
                width: double.infinity,
                padding: EdgeInsets.symmetric(vertical: WanxSpace.sm, horizontal: WanxSpace.md),
                radius: WanxRadius.control,
                child: InkWell(
                  onTap: () {
                    hideAppBarAndBottomBar(false);
                    epubPlayerKey.currentState!.goToCfi(subItem.cfi);
                    closeDrawer();
                  },
                  child: RichText(
                    text: TextSpan(
                      children: [
                        TextSpan(text: subItem.pre, style: prePostStyle),
                        TextSpan(text: subItem.match, style: matchStyle),
                        TextSpan(text: subItem.post, style: prePostStyle),
                      ],
                    ),
                  ),
                ),
              ),
        ],
      );
    },
  );
}

class TocItemWidget extends StatelessWidget {
  const TocItemWidget({
    super.key,
    required this.tocItem,
    required this.depth,
    required this.isExpanded,
    required this.isSelected,
    required this.showProgress,
    required this.progressText,
    required this.onToggle,
    required this.onTap,
  });

  final TocItem tocItem;
  final int depth;
  final bool isExpanded;
  final bool isSelected;
  final bool showProgress;
  final String progressText;
  final VoidCallback? onToggle;
  final VoidCallback onTap;

  TextStyle _baseStyle(BuildContext context) => TextStyle(
        fontSize: WanxType.subhead,
        color: Theme.of(context).colorScheme.onSurface,
      );

  TextStyle _selectedStyle(BuildContext context) => TextStyle(
        fontSize: WanxType.callout,
        color: Theme.of(context).colorScheme.primary,
        fontWeight: FontWeight.bold,
      );

  @override
  Widget build(BuildContext context) {
    final labelStyle =
        isSelected ? _selectedStyle(context) : _baseStyle(context);
    final percentageStyle =
        (isSelected ? _selectedStyle(context) : _baseStyle(context))
            .copyWith(fontSize: WanxType.subhead, fontWeight: FontWeight.w500);

    return Column(
      children: [
        ConstrainedBox(
          constraints: BoxConstraints(
              minHeight: showProgress
                  ? WanxSpace.xxl * 2 - WanxSpace.xs
                  : WanxSpace.xxl + WanxSpace.md),
          child: Padding(
            padding: EdgeInsets.only(
                left: depth == 0
                    ? 0
                    : depth * (WanxSpace.xxl + WanxSpace.sm)),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                if (tocItem.subitems.isNotEmpty)
                  IconButton(
                    tooltip: isExpanded
                        ? MaterialLocalizations.of(context)
                            .expandedIconTapHint
                        : MaterialLocalizations.of(context).collapsedIconTapHint,
                    constraints: const BoxConstraints(
                      minWidth: WanxSpace.xxl + WanxSpace.md,
                      minHeight: WanxSpace.xxl + WanxSpace.md,
                    ),
                    padding: EdgeInsets.zero,
                    icon: Icon(
                      isExpanded ? Icons.expand_less : Icons.expand_more,
                      size: WanxSpace.xxl,
                    ),
                    onPressed: onToggle,
                  ),
                Expanded(
                  child: TextButton(
                    onPressed: onTap,
                    style: const ButtonStyle(
                      alignment: Alignment.centerLeft,
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Expanded(
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                tocItem.label.trim(),
                                style: labelStyle,
                              ),
                              if (showProgress)
                                Padding(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: WanxSpace.md),
                                  child: Row(
                                    children: [
                                      const Icon(
                                          Icons.keyboard_arrow_right_rounded),
                                      const SizedBox(width: WanxSpace.md),
                                      Text(progressText),
                                    ],
                                  ),
                                ),
                            ],
                          ),
                        ),
                        Text(
                          tocItem.percentage,
                          style: percentageStyle,
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        Divider(
          indent: WanxSpace.md,
          endIndent: WanxSpace.xl20,
          thickness: 1,
          color: Theme.of(context).colorScheme.outlineVariant,
        ),
      ],
    );
  }
}

class _VisibleTocEntry {
  const _VisibleTocEntry({
    required this.item,
    required this.key,
    required this.depth,
    required this.isExpanded,
  });

  final TocItem item;
  final String key;
  final int depth;
  final bool isExpanded;
}
