// [book-source] Online preview reading for books that are not
// downloaded yet: the first [previewChapterLimit] chapters can be
// read straight from the source without downloading the whole book
// into the bookshelf. Content is fetched per chapter (same service
// path as downloading, so login cookies apply), cached in memory
// for the session, and the next preview chapter is prefetched.
import 'dart:async';

import 'package:anx_reader/book_source/book_source.dart';
import 'package:anx_reader/page/book_source/book_source_scope.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/material.dart';

/// How many chapters an undownloaded book may preview online.
const int previewChapterLimit = 10;

/// Chapter indexes (into [chapters]) that may be previewed: the
/// first [previewChapterLimit] non-volume chapters, in toc order.
/// Volume rows never consume a preview slot.
List<int> previewChapterIndexes(List<SourceChapter> chapters) {
  final indexes = <int>[];
  for (var i = 0;
      i < chapters.length && indexes.length < previewChapterLimit;
      i++) {
    if (!chapters[i].isVolume) indexes.add(i);
  }
  return indexes;
}

class PreviewReaderPage extends StatefulWidget {
  const PreviewReaderPage({
    super.key,
    required this.source,
    required this.bookTitle,
    required this.chapters,
    required this.initialChapterIndex,
    this.onDownload,
  });

  final BookSource source;
  final String bookTitle;

  /// Full toc; only the first [previewChapterLimit] chapters open.
  final List<SourceChapter> chapters;
  final int initialChapterIndex;

  /// Starts the full download (detail page owns the task). When
  /// null, the end-of-preview action just returns to the detail.
  final VoidCallback? onDownload;

  @override
  State<PreviewReaderPage> createState() => _PreviewReaderPageState();
}

class _PreviewReaderPageState extends State<PreviewReaderPage> {
  late final List<int> _previewIndexes;
  late int _position;
  final _cache = <int, String>{};
  final _inflight = <int, Future<String>>{};
  final _tokens = <int, CancelToken>{};
  final _scrollController = ScrollController();
  bool _loading = true;
  String? _error;
  double _fontSize = WanxType.body;

  int get _chapterIndex => _previewIndexes[_position];
  SourceChapter get _chapter => widget.chapters[_chapterIndex];
  bool get _isLast => _position >= _previewIndexes.length - 1;

  @override
  void initState() {
    super.initState();
    _previewIndexes = previewChapterIndexes(widget.chapters);
    final start = _previewIndexes.indexOf(widget.initialChapterIndex);
    _position = start < 0 ? 0 : start;
    _load();
  }

  @override
  void dispose() {
    for (final token in _tokens.values) {
      token.cancel('preview closed');
    }
    _scrollController.dispose();
    super.dispose();
  }

  /// Fetch (or reuse) one chapter's text. Concurrent requests for
  /// the same chapter share one fetch, so prefetch + tap-next never
  /// double-hits the source.
  Future<String> _fetch(int chapterIndex) {
    final cached = _cache[chapterIndex];
    if (cached != null) return Future.value(cached);
    final existing = _inflight[chapterIndex];
    if (existing != null) return existing;
    final token = CancelToken();
    _tokens[chapterIndex] = token;
    final future = bookSourceService
        .content(widget.source, widget.chapters[chapterIndex].url,
            cancelToken: token)
        .then((text) {
      _cache[chapterIndex] = text;
      return text;
    }).whenComplete(() {
      _inflight.remove(chapterIndex);
      _tokens.remove(chapterIndex);
    });
    _inflight[chapterIndex] = future;
    return future;
  }

  Future<void> _load() async {
    final chapterIndex = _chapterIndex;
    final cached = _cache[chapterIndex];
    if (cached != null && cached.trim().isNotEmpty) {
      setState(() {
        _loading = false;
        _error = null;
      });
      _prefetchNext();
      return;
    }
    // Empty cached text (failed/blank fetch) must refetch on retry.
    _cache.remove(chapterIndex);
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final text = await _fetch(chapterIndex);
      if (!mounted || _chapterIndex != chapterIndex) return;
      setState(() {
        _loading = false;
        _error = text.trim().isEmpty ? '本章没有返回正文，可能是书源暂时不可用或需要登录。' : null;
      });
      if (_error == null) _prefetchNext();
    } catch (e) {
      if (!mounted || _chapterIndex != chapterIndex) return;
      setState(() {
        _loading = false;
        _error = '$e';
      });
    }
  }

  void _prefetchNext() {
    if (_isLast) return;
    final next = _previewIndexes[_position + 1];
    if (_cache.containsKey(next)) return;
    // Best effort only: a failed prefetch is retried for real when
    // the user actually turns to that chapter.
    unawaited(_fetch(next).then((_) {}, onError: (_) {}));
  }

  void _go(int delta) {
    final next = _position + delta;
    if (next < 0 || next >= _previewIndexes.length) return;
    setState(() => _position = next);
    if (_scrollController.hasClients) _scrollController.jumpTo(0);
    _load();
  }

  void _downloadAndReturn() {
    widget.onDownload?.call();
    Navigator.of(context).pop();
  }

  Widget _body(BuildContext context) {
    final theme = Theme.of(context);
    if (_loading) {
      return WanxStateView(
        icon: Icons.hourglass_top_outlined,
        title: '正在加载本章…',
        message: '向 ${widget.source.bookSourceName} 请求正文，慢源可能需要几秒。',
      );
    }
    if (_error != null) {
      return WanxStateView(
        icon: Icons.cloud_off,
        title: '本章加载失败',
        message: '$_error\n可重试，或下载全本后离线阅读。',
        tone: WanxTone.danger,
        primaryLabel: '重试',
        onPrimary: _load,
        secondaryLabel: '下载全本',
        onSecondary: _downloadAndReturn,
      );
    }
    final text = _cache[_chapterIndex] ?? '';
    final paragraphs = text
        .split('\n')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    return ListView.builder(
      controller: _scrollController,
      padding: const EdgeInsets.only(
          left: WanxSpace.page,
          top: WanxSpace.md,
          right: WanxSpace.page,
          bottom: WanxSpace.xl,
      ),
      itemCount: paragraphs.length + 1,
      itemBuilder: (context, i) {
        if (i == 0) {
          return Padding(
            padding: const EdgeInsets.only(bottom: WanxSpace.md),
            child: Text(
              _chapter.title,
              style: theme.textTheme.titleLarge
                  ?.copyWith(
                      fontWeight: FontWeight.w700,
                      height: WanxType.leadingTitle3),
            ),
          );
        }
        final paragraph = paragraphs[i - 1];
        final image = chapterImageMarkerRegExp.firstMatch(paragraph);
        if (image != null && image.group(0) == paragraph) {
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: WanxSpace.sm),
            child: Image.network(
              image.group(1)!,
              fit: BoxFit.contain,
              semanticLabel: '章节插图',
              errorBuilder: (_, __, ___) => Row(
                children: [
                  Icon(Icons.image_not_supported_outlined,
                      size: WanxIconSize.md,
                      color: theme.colorScheme.onSurfaceVariant),
                  const SizedBox(width: WanxSpace.sm),
                  Expanded(
                    child: Text(
                      '插图加载失败，正文不受影响。',
                      style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant),
                    ),
                  ),
                ],
              ),
            ),
          );
        }
        return Padding(
          padding: const EdgeInsets.only(bottom: WanxSpace.md),
          child: Text(
            paragraph,
            style: TextStyle(
                fontSize: _fontSize,
                height: 1.8,
                color: theme.colorScheme.onSurface,
              ),
          ),
        );
      },
    );
  }

  Widget _bottomBar(BuildContext context) {
    final theme = Theme.of(context);
    return SafeArea(
      top: false,
      child: Container(
        padding: const EdgeInsets.only(
            left: WanxSpace.page,
            top: WanxSpace.sm,
            right: WanxSpace.page,
            bottom: WanxSpace.md,
        ),
        decoration: BoxDecoration(
          color: theme.colorScheme.surfaceContainerLow,
          border: Border(
              top: BorderSide(color: theme.colorScheme.outlineVariant)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_isLast && !_loading && _error == null)
              Padding(
                padding: const EdgeInsets.only(bottom: WanxSpace.sm),
                child: Text(
                  '预阅读到此结束，下载全本后可继续读后面的章节。',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant),
                ),
              ),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _position == 0 ? null : () => _go(-1),
                    icon: const Icon(Icons.chevron_left),
                    label: const Text('上一章'),
                  ),
                ),
                const SizedBox(width: WanxSpace.sm),
                if (_isLast)
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: _downloadAndReturn,
                      icon: const Icon(Icons.download_outlined),
                      label: const Text('下载全本继续读'),
                    ),
                  )
                else
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: () => _go(1),
                      icon: const Icon(Icons.chevron_right),
                      label: const Text('下一章'),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(_chapter.title,
                maxLines: 1, overflow: TextOverflow.ellipsis),
            Text(
              '预阅读 ${_position + 1}/${_previewIndexes.length}'
              ' · 《${widget.bookTitle}》',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant),
            ),
          ],
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.text_decrease),
            tooltip: '减小字号',
            onPressed: _fontSize <= 14
                ? null
                : () => setState(() => _fontSize -= 1),
          ),
          IconButton(
            icon: const Icon(Icons.text_increase),
            tooltip: '增大字号',
            onPressed: _fontSize >= 24
                ? null
                : () => setState(() => _fontSize += 1),
          ),
        ],
      ),
      bottomNavigationBar: _bottomBar(context),
      body: _body(context),
    );
  }
}
