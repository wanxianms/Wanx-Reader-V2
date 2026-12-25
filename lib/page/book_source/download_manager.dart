// [book-source] Global download manager / V2 download coordinator.
// Chapter downloads run concurrently (5 workers) and keep going after
// the detail page is popped. V2: task + chapter state is persisted in
// source.db (download_tasks/download_chapters) with per-task chapter
// cache files, so interrupted tasks recover on next launch and failed
// chapters can be retried without re-downloading succeeded ones.
// The in-memory task is only a runtime mirror for UI progress.
// JS rule evaluation stays serialized inside WebViewJsEngine's queue;
// HTTP fetches overlap (per-host start throttling in SourceHttp).
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:anx_reader/book_source/book_source.dart';
import 'package:anx_reader/dao/book.dart' show bookDao;
import 'package:anx_reader/page/book_source/book_source_scope.dart';
import 'package:anx_reader/providers/book_list.dart';
import 'package:anx_reader/service/book.dart' show getBookMetadata;
import 'package:anx_reader/service/md5_service.dart';
import 'package:anx_reader/service/download_notification.dart';
import 'package:anx_reader/service/storage_space.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

class BookDownloadTask extends ChangeNotifier {
  BookDownloadTask({required this.key, required this.name, required this.total});

  final String key;
  final String name;
  final int total;
  int done = 0;
  int failed = 0;
  bool running = true;
  bool finished = false;
  String? error;
  DownloadTaskStatus status = DownloadTaskStatus.queued;
  String? taskId;
  bool pauseRequested = false;
  bool cancelRequested = false;
  final List<String> failedTitles = [];
  DateTime _lastNotify = DateTime.fromMillisecondsSinceEpoch(0);

  double get progress => total == 0 ? 0 : done / total;

  void _tick({bool force = false}) {
    final now = DateTime.now();
    if (!force && now.difference(_lastNotify).inMilliseconds < 200) return;
    _lastNotify = now;
    notifyListeners();
  }
}

class BookDownloadManager {
  BookDownloadManager._() {
    // Notification pause/resume/cancel buttons (Android FGS).
    DownloadNotification.setActionHandler(_onNotificationAction);
  }
  static final BookDownloadManager instance = BookDownloadManager._();

  static const int concurrency = 5;

  final Map<String, BookDownloadTask> _tasks = {};
  late final DownloadDao _downloadDao = DownloadDao(bookSourceDao);
  bool _recoveryStarted = false;

  static String keyOf(String sourceUrl, String bookUrl) =>
      '$sourceUrl\n$bookUrl';

  BookDownloadTask? taskFor(String sourceUrl, String bookUrl) =>
      _tasks[keyOf(sourceUrl, bookUrl)];

  /// Start (or re-attach to) a whole-book download. Returns immediately;
  /// the task keeps running regardless of page lifecycle and imports
  /// into the bookshelf + toasts when done.
  BookDownloadTask start({
    required BookSource source,
    required SearchBook book,
    required SourceBookInfo info,
    required List<SourceChapter> chapters,
    required ProviderContainer container,
  }) {
    return _start(source, book, info, chapters, container);
  }

  BookDownloadTask _start(
    BookSource source,
    SearchBook book,
    SourceBookInfo info,
    List<SourceChapter> chapters,
    ProviderContainer? container,
  ) {
    final key = keyOf(source.bookSourceUrl, book.bookUrl);
    final existing = _tasks[key];
    if (existing != null && existing.running) return existing;
    final task = BookDownloadTask(
      key: key,
      name: info.name.isEmpty ? book.name : info.name,
      total: chapters.length,
    );
    _tasks[key] = task;
    unawaited(_run(task, source, book, info, chapters, container));
    return task;
  }

  /// Pause a running task at the next chapter boundary.
  void pause(String sourceUrl, String bookUrl) {
    final task = taskFor(sourceUrl, bookUrl);
    if (task != null && task.running) task.pauseRequested = true;
  }

  void cancel(String sourceUrl, String bookUrl) {
    final task = taskFor(sourceUrl, bookUrl);
    if (task != null && task.running) task.cancelRequested = true;
  }

  /// Retry only failed chapters of a finished/failed task. Succeeded
  /// chapters are reused from the persisted cache files.
  Future<BookDownloadTask?> retryFailed({
    required BookSource source,
    required SearchBook book,
    required SourceBookInfo info,
    required List<SourceChapter> chapters,
    required ProviderContainer container,
  }) async {
    final key = downloadTaskKey(source.bookSourceUrl, book.bookUrl);
    final record = await _downloadDao.getByKey(key);
    if (record != null) {
      await _downloadDao.resetChapters(record.id,
          from: [DownloadChapterStatus.failed]);
    }
    return _start(source, book, info, chapters, container);
  }

  // --- Download center (V2 stage 6) ---
  Future<List<DownloadTaskRecord>> listAllTasks() => _downloadDao.listAll();

  BookDownloadTask? runtimeTaskFor(DownloadTaskRecord record) =>
      taskFor(record.sourceUrl, record.bookUrl);

  void pauseRecord(DownloadTaskRecord record) =>
      pause(record.sourceUrl, record.bookUrl);

  void cancelRecord(DownloadTaskRecord record) =>
      cancel(record.sourceUrl, record.bookUrl);

  Future<void> deleteRecord(DownloadTaskRecord record) async {
    cancelRecord(record);
    await DownloadNotification.remove(
        keyOf(record.sourceUrl, record.bookUrl));
    _tasks.remove(keyOf(record.sourceUrl, record.bookUrl));
    await _downloadDao.deleteTask(record.id);
    try {
      final docs = await getApplicationDocumentsDirectory();
      final dir = Directory(p.join(docs.path, 'downloads', record.id));
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {}
  }

  /// Resume / retry a persisted task from the download center.
  /// [retryFailedOnly] resets failed chapters first; succeeded
  /// chapters are reused from cache either way.
  Future<bool> resumeRecord(
    DownloadTaskRecord record, {
    ProviderContainer? container,
    bool retryFailedOnly = false,
  }) async {
    final sources = await bookSourceDao.listSources();
    BookSource? source;
    for (final s in sources) {
      if (s.bookSourceUrl == record.sourceUrl) source = s;
    }
    if (source == null) {
      sourceToast('书源已删除，无法继续下载');
      return false;
    }
    final chapterRecords = await _downloadDao.listChapters(record.id);
    if (chapterRecords.isEmpty) {
      sourceToast('没有可恢复的章节记录');
      return false;
    }
    if (retryFailedOnly) {
      await _downloadDao.resetChapters(record.id,
          from: [DownloadChapterStatus.failed]);
    }
    final chapters = chapterRecords
        .map((c) => SourceChapter(
            title: c.chapterTitle,
            url: c.chapterUrl,
            isVolume: c.isVolume,
            isVip: c.isVip))
        .toList();
    final book = SearchBook(
      name: record.bookName,
      author: record.author,
      intro: record.intro,
      coverUrl: record.coverUrl,
      bookUrl: record.bookUrl,
      sourceUrl: record.sourceUrl,
      sourceName: record.sourceName,
    );
    final info = SourceBookInfo(
      name: record.bookName,
      author: record.author,
      intro: record.intro,
      coverUrl: record.coverUrl,
      tocUrl: record.tocUrl,
      bookUrl: record.bookUrl,
      sourceUrl: record.sourceUrl,
    );
    _start(source, book, info, chapters, container);
    return true;
  }

  void _onNotificationAction(String action, String key) {
    final task = _tasks[key];
    switch (action) {
      case 'pause':
        if (task != null && task.running) task.pauseRequested = true;
      case 'cancel':
        if (task != null && task.running) {
          task.cancelRequested = true;
        } else {
          unawaited(_cancelPersisted(key));
        }
      case 'resume':
        unawaited(_resumeByKey(key));
    }
  }

  Future<void> _resumeByKey(String key) async {
    final parts = key.split('\n');
    if (parts.length != 2) return;
    final record = await _downloadDao
        .getByKey(downloadTaskKey(parts[0], parts[1]));
    if (record != null) await resumeRecord(record);
  }

  Future<void> _cancelPersisted(String key) async {
    final parts = key.split('\n');
    if (parts.length != 2) return;
    final record = await _downloadDao
        .getByKey(downloadTaskKey(parts[0], parts[1]));
    if (record != null) {
      await _downloadDao.transition(record, DownloadTaskStatus.cancelled);
    }
    await DownloadNotification.remove(key);
  }

  String _statusLabel(DownloadTaskStatus s) => switch (s) {
        DownloadTaskStatus.queued => '等待中',
        DownloadTaskStatus.preparing => '准备中',
        DownloadTaskStatus.downloading => '下载中',
        DownloadTaskStatus.paused => '已暂停',
        DownloadTaskStatus.waitingRetry => '待重试',
        DownloadTaskStatus.building => '生成电子书',
        DownloadTaskStatus.validating => '校验中',
        DownloadTaskStatus.importing => '加入书架',
        DownloadTaskStatus.completed => '已完成',
        DownloadTaskStatus.completedPartial => '部分完成',
        DownloadTaskStatus.failed => '失败',
        DownloadTaskStatus.cancelled => '已取消',
      };

  void _notifyTask(BookDownloadTask task, {bool paused = false}) {
    unawaited(DownloadNotification.show(
      key: task.key,
      title: '《${task.name}》',
      text: DownloadNotification.progressText(
        done: task.done,
        total: task.total,
        failed: task.failed,
        statusLabel: paused ? '已暂停' : _statusLabel(task.status),
      ),
      done: task.done,
      total: task.total,
      state: paused ? 'paused' : 'running',
    ));
  }

  /// Chapters of a persisted task, for the task detail page.
  Future<List<DownloadChapterRecord>> listChapters(
          DownloadTaskRecord record) =>
      _downloadDao.listChapters(record.id);

  /// Startup recovery scan: tasks left in a non-terminal state by a
  /// killed process are resumed from persisted chapter cache. Safe to
  /// call repeatedly; only the first call does work.
  Future<void> recoverInterrupted() async {
    if (_recoveryStarted) return;
    _recoveryStarted = true;
    try {
      final interrupted = await _downloadDao.listByStatuses([
        DownloadTaskStatus.queued,
        DownloadTaskStatus.preparing,
        DownloadTaskStatus.downloading,
        DownloadTaskStatus.building,
        DownloadTaskStatus.validating,
        DownloadTaskStatus.importing,
        DownloadTaskStatus.waitingRetry,
      ]);
      if (interrupted.isEmpty) return;
      final sources = await bookSourceDao.listSources();
      final byUrl = {for (final s in sources) s.bookSourceUrl: s};
      for (final record in interrupted) {
        final source = byUrl[record.sourceUrl];
        if (source == null) {
          await _downloadDao.transition(record, DownloadTaskStatus.failed,
              errorCode: 'source_rule_error',
              errorMessage: '书源已删除，无法恢复下载');
          continue;
        }
        if (taskFor(record.sourceUrl, record.bookUrl)?.running ?? false) {
          continue;
        }
        final chapterRecords = await _downloadDao.listChapters(record.id);
        if (chapterRecords.isEmpty) continue;
        // Chapters caught mid-download / cache files lost -> pending.
        for (final c in chapterRecords) {
          if (c.status == DownloadChapterStatus.downloading ||
              (c.status == DownloadChapterStatus.succeeded &&
                  (c.cachePath == null ||
                      !await File(c.cachePath!).exists()))) {
            c.status = DownloadChapterStatus.pending;
            c.cachePath = null;
            await _downloadDao.updateChapter(c);
          }
        }
        final chapters = chapterRecords
            .map((c) => SourceChapter(
                title: c.chapterTitle,
                url: c.chapterUrl,
                isVolume: c.isVolume,
                isVip: c.isVip))
            .toList();
        final book = SearchBook(
          name: record.bookName,
          author: record.author,
          intro: record.intro,
          coverUrl: record.coverUrl,
          bookUrl: record.bookUrl,
          sourceUrl: record.sourceUrl,
          sourceName: record.sourceName,
        );
        final info = SourceBookInfo(
          name: record.bookName,
          author: record.author,
          intro: record.intro,
          coverUrl: record.coverUrl,
          tocUrl: record.tocUrl,
          bookUrl: record.bookUrl,
          sourceUrl: record.sourceUrl,
        );
        // Move back to a resumable state; _run re-queues via upsert.
        record.status = DownloadTaskStatus.waitingRetry;
        _start(source, book, info, chapters, null);
      }
    } catch (_) {
      // Recovery must never block app startup.
    }
  }

  Future<Directory> _taskDir(String taskId) async {
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory(p.join(docs.path, 'downloads', taskId, 'chapters'));
    await dir.create(recursive: true);
    return dir;
  }

  Future<void> _run(
    BookDownloadTask task,
    BookSource source,
    SearchBook book,
    SourceBookInfo info,
    List<SourceChapter> chapters,
    ProviderContainer? container,
  ) async {
    DownloadTaskRecord? record;
    unawaited(DownloadNotification.requestPermission());
    _notifyTask(task);
    try {
      // V2: fail early with a clear message when the disk is full.
      final storageWarning =
          await StorageSpace.warningIfLow(chapters.length * 64 * 1024);
      if (storageWarning != null) throw StateError(storageWarning);
      // --- Persist task + TOC snapshot (V2) ---
      final taskKey = downloadTaskKey(source.bookSourceUrl, book.bookUrl);
      record = await _downloadDao.upsertTask(DownloadTaskRecord(
        id: taskKey.substring(0, 32),
        taskKey: taskKey,
        sourceUrl: source.bookSourceUrl,
        sourceName: source.bookSourceName,
        bookUrl: book.bookUrl,
        bookName: task.name,
        author: info.author.isEmpty ? book.author : info.author,
        coverUrl: info.coverUrl.isNotEmpty ? info.coverUrl : book.coverUrl,
        intro: info.intro.isEmpty ? book.intro : info.intro,
        tocUrl: info.tocUrl,
        totalChapters: chapters.length,
      ));
      final rec = record;
      task.taskId = rec.id;
      await _setStatus(task, rec, DownloadTaskStatus.preparing);
      await _downloadDao.snapshotChapters(
        rec.id,
        [
          for (var i = 0; i < chapters.length; i++)
            DownloadChapterRecord(
              taskId: rec.id,
              chapterIndex: i,
              chapterUrl: chapters[i].url,
              chapterTitle: chapters[i].title,
              isVolume: chapters[i].isVolume,
              isVip: chapters[i].isVip,
            ),
        ],
      );
      final chapterRecords = await _downloadDao.listChapters(rec.id);
      final cacheDir = await _taskDir(rec.id);
      await _setStatus(task, rec, DownloadTaskStatus.downloading);

      final results = List<DownloadedChapter?>.filled(chapters.length, null);
      var nextIndex = 0;

      Future<void> worker() async {
        while (true) {
          if (task.cancelRequested || task.pauseRequested) return;
          final i = nextIndex++;
          if (i >= chapters.length) return;
          final chapter = chapters[i];
          final chapterRecord =
              i < chapterRecords.length ? chapterRecords[i] : null;
          if (chapter.isVolume || chapter.url.isEmpty) {
            results[i] =
                DownloadedChapter(title: chapter.title, content: '');
          } else {
            results[i] = await _fetchChapter(
                task, source, chapter, chapterRecord, cacheDir);
          }
          task.done++;
          rec.completedChapters = task.done - task.failed;
          rec.failedChapters = task.failed;
          unawaited(_downloadDao.updateProgress(rec));
          task._tick(force: task.done >= task.total);
          if (task.done % 5 == 0 || task.done >= task.total) {
            _notifyTask(task);
          }
        }
      }

      // Fetch the cover alongside chapters; failure never blocks.
      final coverFuture = _fetchCover(source, book, info);
      await Future.wait(List.generate(
          min(concurrency, max(1, chapters.length)), (_) => worker()));
      final cover = await coverFuture;

      if (task.cancelRequested) {
        await DownloadNotification.remove(task.key);
        await _setStatus(task, rec, DownloadTaskStatus.cancelled);
        sourceToast('《${task.name}》下载已取消');
        return;
      }
      if (task.pauseRequested) {
        await _setStatus(task, rec, DownloadTaskStatus.paused);
        _notifyTask(task, paused: true);
        return;
      }

      await _setStatus(task, rec, DownloadTaskStatus.building);
      // V2: fetch chapter images for embedding (bounded; failures
      // only drop that image, never the chapter).
      final epubImages = await _fetchChapterImages(source, book, results);
      final downloaded = [
        for (var i = 0; i < chapters.length; i++)
          results[i] ??
              DownloadedChapter(title: chapters[i].title, content: '（本章下载失败）'),
      ];
      final bytes = EpubBuilder.build(
        name: task.name,
        author: info.author.isEmpty ? book.author : info.author,
        intro: info.intro.isEmpty ? book.intro : info.intro,
        sourceUrl: source.bookSourceUrl,
        bookUrl: book.bookUrl,
        chapters: downloaded,
        coverBytes: cover?.$1,
        coverExt: cover?.$2 ?? 'jpg',
        images: epubImages,
      );

      // --- Validate before import (V2); never import a broken EPUB ---
      await _setStatus(task, rec, DownloadTaskStatus.validating);
      final validation =
          EpubValidator.validate(bytes, expectedChapters: chapters.length);
      if (!validation.ok) {
        throw StateError('EPUB 校验失败: ${validation.message}');
      }

      final dir = await getApplicationDocumentsDirectory();
      final safeName =
          task.name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
      // Unique temp name per task: concurrent same-name books cannot
      // overwrite each other's EPUB.
      final file = File(p.join(
          dir.path, '$safeName-${rec.id.substring(0, 8)}.epub'));
      final writeWarning = await StorageSpace.warningIfLow(bytes.length);
      if (writeWarning != null) throw StateError(writeWarning);
      await file.writeAsBytes(bytes, flush: true);
      rec.epubTempPath = file.path;
      await bookSourceDao.upsertSourceBook(
        sourceUrl: source.bookSourceUrl,
        bookUrl: book.bookUrl,
        tocUrl: info.tocUrl,
        name: info.name,
        author: info.author,
        coverUrl: info.coverUrl.isNotEmpty ? info.coverUrl : book.coverUrl,
        downloadedChapters: downloaded.length,
        totalChapters: chapters.length,
        epubPath: file.path,
      );
      await _setStatus(task, rec, DownloadTaskStatus.importing,
          epubTempPath: file.path);
      // Same import pipeline as importBook(), but via the app-level
      // container so it works after the detail page is gone.
      final md5 = await MD5Service.calculateFileMd5(file.path);
      await getBookMetadata(file, md5: md5);
      // Import completes via WebView callback; resolve the library id
      // by md5 and link source_books -> library book (V2).
      String? libraryBookId;
      if (md5 != null) {
        for (var attempt = 0; attempt < 50; attempt++) {
          final libraryBook = await bookDao.getBookByMd5(md5);
          if (libraryBook != null) {
            libraryBookId = '${libraryBook.id}';
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }
      }
      if (libraryBookId != null) {
        await bookSourceDao.linkSourceBookToLibrary(
          sourceUrl: source.bookSourceUrl,
          bookUrl: book.bookUrl,
          libraryBookId: libraryBookId,
          downloadTaskId: rec.id,
          downloadStatus:
              task.failed == 0 ? 'completed' : 'completed_partial',
        );
      }
      container?.read(bookListProvider.notifier).refresh();
      task.finished = true;
      await _setStatus(
        task,
        rec,
        task.failed == 0
            ? DownloadTaskStatus.completed
            : DownloadTaskStatus.completedPartial,
        finalBookId: libraryBookId,
      );
      await DownloadNotification.remove(task.key);
      sourceToast(task.failed == 0
          ? '《${task.name}》已下载并加入书架'
          : '《${task.name}》已加入书架，${task.failed} 章下载失败');
    } catch (e) {
      task.error = '$e';
      if (record != null) {
        // Keep chapter cache; task can be retried/recovered.
        final ok = await _downloadDao.transition(
            record, DownloadTaskStatus.waitingRetry,
            errorCode: classifyDownloadError(e), errorMessage: '$e');
        if (!ok) {
          await _downloadDao.transition(record, DownloadTaskStatus.failed,
              errorCode: classifyDownloadError(e), errorMessage: '$e');
        }
        task.status = record.status;
      }
      await DownloadNotification.remove(task.key);
      sourceToast('《${task.name}》下载失败：$e');
    } finally {
      task.running = false;
      task._tick(force: true);
    }
  }

  Future<void> _setStatus(
    BookDownloadTask task,
    DownloadTaskRecord record,
    DownloadTaskStatus next, {
    String? epubTempPath,
    String? finalBookId,
  }) async {
    await _downloadDao.transition(record, next,
        epubTempPath: epubTempPath, finalBookId: finalBookId);
    task.status = record.status;
    task._tick(force: true);
    if (task.running && next != DownloadTaskStatus.paused) {
      _notifyTask(task);
    }
  }

  Future<List<EpubImage>> _fetchChapterImages(
    BookSource source,
    SearchBook book,
    List<DownloadedChapter?> results,
  ) async {
    final urls = <String>{};
    for (final chapter in results) {
      if (chapter == null) continue;
      for (final m
          in chapterImageMarkerRegExp.allMatches(chapter.content)) {
        urls.add(m.group(1)!);
        if (urls.length >= 200) break;
      }
      if (urls.length >= 200) break;
    }
    final images = <EpubImage>[];
    for (final url in urls) {
      try {
        final resp = await bookSourceHttp.fetch(
          source,
          AnalyzedUrl(url: url, headers: {'Referer': book.bookUrl}),
          retries: 1,
        );
        if (resp.status < 200 || resp.status >= 300) continue;
        if (resp.bytes.length < 100 || resp.bytes.length > 10 * 1024 * 1024) {
          continue;
        }
        final ext = _imageExt(resp.bytes);
        if (ext == null) continue;
        images.add(EpubImage(sourceUrl: url, bytes: resp.bytes, ext: ext));
      } catch (_) {
        // Image failure never blocks the book.
      }
    }
    return images;
  }

  /// Download the cover image to embed in the EPUB. Tries the detail
  /// cover first, then the search/explore cover. Any failure returns
  /// null so the book still downloads without a cover.
  Future<(Uint8List, String)?> _fetchCover(
      BookSource source, SearchBook book, SourceBookInfo info) async {
    final candidates = <String>{
      if (info.coverUrl.trim().isNotEmpty) info.coverUrl.trim(),
      if (book.coverUrl.trim().isNotEmpty) book.coverUrl.trim(),
    };
    for (var url in candidates) {
      try {
        // Legado cover URLs may carry ,{...} request options; drop them.
        final optIndex = url.indexOf(',{');
        if (optIndex > 0) url = url.substring(0, optIndex);
        Uint8List bytes;
        if (url.startsWith('data:')) {
          final comma = url.indexOf(',');
          if (comma < 0) continue;
          bytes = base64Decode(url.substring(comma + 1));
        } else {
          if (!url.startsWith('http://') && !url.startsWith('https://')) {
            continue;
          }
          final resp = await bookSourceHttp.fetch(
            source,
            AnalyzedUrl(url: url, headers: {'Referer': book.bookUrl}),
            retries: 1,
          );
          if (resp.status < 200 || resp.status >= 300) continue;
          bytes = resp.bytes;
        }
        final ext = _imageExt(bytes);
        if (ext != null && bytes.length > 100) return (bytes, ext);
      } catch (_) {
        // Try the next candidate / give up silently.
      }
    }
    return null;
  }

  static String? _imageExt(Uint8List b) {
    if (b.length < 12) return null;
    if (b[0] == 0xFF && b[1] == 0xD8) return 'jpg';
    if (b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47) {
      return 'png';
    }
    if (b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46) return 'gif';
    if (b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46 &&
        b[8] == 0x57 && b[9] == 0x45 && b[10] == 0x42 && b[11] == 0x50) {
      return 'webp';
    }
    return null;
  }

  Future<DownloadedChapter> _fetchChapter(
    BookDownloadTask task,
    BookSource source,
    SourceChapter chapter,
    DownloadChapterRecord? chapterRecord,
    Directory cacheDir,
  ) async {
    // 1) Persisted per-task cache file (hash-verified).
    if (chapterRecord?.status == DownloadChapterStatus.succeeded &&
        chapterRecord?.cachePath != null) {
      try {
        final cached = await File(chapterRecord!.cachePath!).readAsString();
        if (chapterRecord.contentHash == null ||
            sha256.convert(utf8.encode(cached)).toString() ==
                chapterRecord.contentHash) {
          return DownloadedChapter(title: chapter.title, content: cached);
        }
      } catch (_) {
        // Fall through to refetch.
      }
    }
    // 2) Legacy chapter_cache table.
    var text =
        await bookSourceDao.getChapter(source.bookSourceUrl, chapter.url);
    if (text == null) {
      Object? lastError;
      for (var attempt = 0; attempt < 2; attempt++) {
        try {
          text = await bookSourceService.content(source, chapter.url);
          if (text.trim().isEmpty) {
            throw StateError('正文为空');
          }
          await bookSourceDao.putChapter(
              source.bookSourceUrl, chapter.url, chapter.title, text);
          break;
        } catch (e) {
          lastError = e;
          text = null;
          if (attempt == 0) {
            await Future<void>.delayed(const Duration(seconds: 1));
          }
        }
      }
      if (text == null) {
        task.failed++;
        task.failedTitles.add(chapter.title);
        if (chapterRecord != null) {
          chapterRecord.status = DownloadChapterStatus.failed;
          chapterRecord.retryCount++;
          chapterRecord.errorCode =
              classifyDownloadError(lastError ?? 'unknown');
          chapterRecord.errorMessage = '$lastError';
          await _downloadDao.updateChapter(chapterRecord);
        }
        return DownloadedChapter(
            title: chapter.title, content: '（本章下载失败：$lastError）');
      }
    }
    // Persist to per-task cache file + chapter row.
    if (chapterRecord != null) {
      try {
        final name =
            '${(chapterRecord.chapterIndex + 1).toString().padLeft(6, '0')}.txt';
        final file = File(p.join(cacheDir.path, name));
        await file.writeAsString(text, flush: true);
        chapterRecord.cachePath = file.path;
        chapterRecord.contentHash =
            sha256.convert(utf8.encode(text)).toString();
        chapterRecord.contentLength = text.length;
        chapterRecord.status = DownloadChapterStatus.succeeded;
        chapterRecord.errorCode = null;
        chapterRecord.errorMessage = null;
        await _downloadDao.updateChapter(chapterRecord);
      } catch (_) {
        // Cache persistence failure must not fail the chapter itself.
      }
    }
    return DownloadedChapter(title: chapter.title, content: text);
  }
}

final bookDownloadManager = BookDownloadManager.instance;
