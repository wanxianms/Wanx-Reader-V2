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
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart' show bookDao;
import 'package:anx_reader/page/book_source/book_source_scope.dart';
import 'package:anx_reader/providers/book_list.dart';
import 'package:anx_reader/service/book.dart' show getBookMetadata;
import 'package:anx_reader/service/md5_service.dart';
import 'package:anx_reader/service/download_notification.dart';
import 'package:anx_reader/service/orphan_files.dart';
import 'package:anx_reader/service/storage_space.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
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
  int priority = 0;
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

/// FIFO-with-priority async semaphore. Capacity is read live so
/// changing the concurrency setting applies to waiting chapters.
class _PriorityGate {
  _PriorityGate(this._capacity);
  final int Function() _capacity;
  int _active = 0;
  final List<(int, Completer<void>)> _waiters = [];

  Future<void> acquire(int priority) {
    if (_active < _capacity() && _waiters.isEmpty) {
      _active++;
      return Future.value();
    }
    final completer = Completer<void>();
    _waiters.add((priority, completer));
    return completer.future;
  }

  void release() {
    _active--;
    while (_waiters.isNotEmpty && _active < _capacity()) {
      var best = 0;
      for (var i = 1; i < _waiters.length; i++) {
        if (_waiters[i].$1 > _waiters[best].$1) best = i;
      }
      final waiter = _waiters.removeAt(best);
      _active++;
      waiter.$2.complete();
    }
  }
}

class _QueuedJob {
  _QueuedJob(this.task, this.run, this.seq);
  final BookDownloadTask task;
  final Future<void> Function() run;
  final int seq;
}

class BookDownloadManager {
  BookDownloadManager._() {
    // Notification pause/resume/cancel buttons (Android FGS).
    DownloadNotification.setActionHandler(_onNotificationAction);
  }
  static final BookDownloadManager instance = BookDownloadManager._();

  /// Configurable global chapter concurrency (Prefs, default 5).
  static int get concurrency => Prefs().downloadConcurrency;

  /// Configurable per-source chapter concurrency (Prefs, default 2).
  static int get perSourceConcurrency =>
      Prefs().downloadPerSourceConcurrency;

  /// At most this many books run at once; the rest wait in the
  /// priority queue (higher priority first, then FIFO).
  static const int maxActiveBooks = 2;

  final Map<String, BookDownloadTask> _tasks = {};
  late final DownloadDao _downloadDao = DownloadDao(bookSourceDao);
  bool _recoveryStarted = false;
  final List<_QueuedJob> _queue = [];
  int _activeBooks = 0;
  int _jobSeq = 0;
  late final _PriorityGate _globalGate =
      _PriorityGate(() => concurrency);
  final Map<String, _PriorityGate> _sourceGates = {};

  _PriorityGate _gateFor(String sourceUrl) => _sourceGates.putIfAbsent(
      sourceUrl, () => _PriorityGate(() => perSourceConcurrency));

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
    int priority = 0,
  }) {
    return _start(source, book, info, chapters, container,
        priority: priority);
  }

  BookDownloadTask _start(
    BookSource source,
    SearchBook book,
    SourceBookInfo info,
    List<SourceChapter> chapters,
    ProviderContainer? container, {
    int priority = 0,
  }) {
    final key = keyOf(source.bookSourceUrl, book.bookUrl);
    final existing = _tasks[key];
    if (existing != null && existing.running) return existing;
    final task = BookDownloadTask(
      key: key,
      name: info.name.isEmpty ? book.name : info.name,
      total: chapters.length,
    )..priority = priority;
    _tasks[key] = task;
    _syncRecoverySchedule();
    _queue.add(_QueuedJob(
        task, () => _run(task, source, book, info, chapters, container),
        _jobSeq++));
    _pumpQueue();
    return task;
  }

  void _pumpQueue() {
    _queue.sort((a, b) {
      final byPriority = b.task.priority.compareTo(a.task.priority);
      return byPriority != 0 ? byPriority : a.seq.compareTo(b.seq);
    });
    while (_activeBooks < maxActiveBooks && _queue.isNotEmpty) {
      final job = _queue.removeAt(0);
      if (job.task.cancelRequested) {
        job.task.running = false;
        job.task.status = DownloadTaskStatus.cancelled;
        job.task._tick(force: true);
        continue;
      }
      _activeBooks++;
      unawaited(job.run().whenComplete(() {
        _activeBooks--;
        _pumpQueue();
      }));
    }
  }

  /// Raise/lower a task in the queue; persisted and applied to
  /// waiting chapter slots immediately.
  Future<void> setPriority(DownloadTaskRecord record, int priority) async {
    final clamped = priority.clamp(-10, 10);
    record.priority = clamped;
    final runtime = runtimeTaskFor(record);
    if (runtime != null) runtime.priority = clamped;
    await _downloadDao.setPriority(record.id, clamped);
    _pumpQueue();
  }

  /// Pause a running task at the next chapter boundary.
  void pause(String sourceUrl, String bookUrl) {
    final task = taskFor(sourceUrl, bookUrl);
    if (task != null && task.running) task.pauseRequested = true;
  }

  void cancel(String sourceUrl, String bookUrl) {
    final task = taskFor(sourceUrl, bookUrl);
    if (task == null || !task.running) return;
    task.cancelRequested = true;
    // Still queued: drop it now instead of waiting for a slot.
    final before = _queue.length;
    _queue.removeWhere((job) => job.task == task);
    if (_queue.length != before) {
      task.running = false;
      task.status = DownloadTaskStatus.cancelled;
      task._tick(force: true);
      unawaited(DownloadNotification.remove(task.key));
      _pumpQueue();
    }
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
    _start(source, book, info, chapters, container,
        priority: record.priority);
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

  /// Keep the WorkManager recovery backstop in sync with the set of
  /// unfinished runtime tasks.
  void _syncRecoverySchedule() {
    final unfinished =
        _tasks.values.where((t) => t.running && !t.finished).toList();
    unawaited(DownloadNotification.scheduleRecovery(
      unfinished: unfinished.isNotEmpty,
      title: unfinished.isEmpty ? null : '《${unfinished.first.name}》',
      count: unfinished.length,
    ));
  }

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

  /// Orphan scan (read-only): unreferenced book/cover files, cache
  /// dirs of deleted tasks, stale temp EPUBs. Recent files skipped.
  Future<OrphanScanReport> scanOrphans() async {
    final docs = await getApplicationDocumentsDirectory();
    final referenced = <String>{};
    void addPath(String? path) {
      if (path == null || path.isEmpty) return;
      referenced.add(p.normalize(p.absolute(path)));
      if (!p.isAbsolute(path)) {
        referenced.add(p.normalize(p.join(documentPath, path)));
      }
    }

    for (final book in await bookDao.selectBooks()) {
      addPath(book.fileFullPath);
      addPath(book.coverFullPath);
      addPath(book.filePath);
      addPath(book.coverPath);
    }
    for (final path in await bookSourceDao.listDownloadedEpubPaths()) {
      addPath(path);
    }
    final tasks = await _downloadDao.listAll();
    for (final t in tasks) {
      addPath(t.epubTempPath);
    }
    return OrphanFileScanner(
      documentsPath: docs.path,
      referencedPaths: referenced,
      knownDownloadTaskIds: tasks.map((t) => t.id).toSet(),
    ).scan();
  }

  Future<int> cleanupOrphans(OrphanScanReport report) async {
    // Re-scan references at delete time via a fresh scanner.
    final fresh = await scanOrphans();
    final wanted = report.orphans.map((o) => o.path).toSet();
    final safe = OrphanScanReport(
        fresh.orphans.where((o) => wanted.contains(o.path)).toList());
    final docs = await getApplicationDocumentsDirectory();
    return OrphanFileScanner(
      documentsPath: docs.path,
      referencedPaths: const {},
      knownDownloadTaskIds: const {},
    ).cleanup(safe);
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
        _start(source, book, info, chapters, null,
            priority: record.priority);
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
        priority: task.priority,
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
      unawaited(DownloadNotification.showComplete(
        key: task.key,
        title: '《${task.name}》${task.failed == 0 ? '下载完成' : '部分完成'}',
        text: DownloadNotification.completeText(
            total: task.total, failed: task.failed),
      ));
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
      unawaited(DownloadNotification.showComplete(
        key: task.key,
        title: '《${task.name}》下载失败',
        text: DownloadNotification.completeText(
            total: task.total, failed: task.failed, error: '$e'),
      ));
      sourceToast('《${task.name}》下载失败：$e');
    } finally {
      task.running = false;
      task._tick(force: true);
      _syncRecoverySchedule();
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
      // Classified retry with exponential backoff + jitter (V2 plan
      // 4.7): timeouts/server errors retry, rule/login/empty don't.
      // Global + per-source gates bound real network concurrency;
      // cache hits above never consume a slot.
      var attempt = 0;
      while (true) {
        attempt++;
        await _globalGate.acquire(task.priority);
        try {
          await _gateFor(source.bookSourceUrl).acquire(task.priority);
          try {
            text = await bookSourceService.content(source, chapter.url);
          } finally {
            _gateFor(source.bookSourceUrl).release();
          }
        } catch (e) {
          lastError = e;
          text = null;
        } finally {
          _globalGate.release();
        }
        if (text != null && text.trim().isEmpty) {
          lastError = StateError('正文为空');
          text = null;
        }
        if (text != null) {
          await bookSourceDao.putChapter(
              source.bookSourceUrl, chapter.url, chapter.title, text);
          break;
        }
        final code = classifyDownloadError(lastError ?? 'unknown');
        if (attempt >= maxDownloadAttempts(code) ||
            task.cancelRequested ||
            task.pauseRequested) {
          break;
        }
        await Future<void>.delayed(downloadRetryDelay(code, attempt,
            jitter: Random().nextDouble()));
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
