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
import 'package:anx_reader/models/book.dart' show Book;
import 'package:anx_reader/page/book_source/book_source_scope.dart';
import 'package:anx_reader/providers/book_list.dart';
import 'package:anx_reader/service/book.dart' show getBookMetadata;
import 'package:anx_reader/service/download_storage.dart';
import 'package:anx_reader/service/local_import_service.dart';
import 'package:anx_reader/service/download_notification.dart';
import 'package:anx_reader/service/orphan_files.dart';
import 'package:anx_reader/service/storage_space.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart' show CancelToken, DioException;
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

class BookDownloadTask extends ChangeNotifier {
  BookDownloadTask({required this.key, required this.name, required this.total});

  final String key;
  final String name;
  final int total;

  /// Chapters processed this run (succeeded + failed + skipped).
  int done = 0;
  int succeeded = 0;
  int failed = 0;
  int skipped = 0;
  bool running = true;
  bool finished = false;
  String? error;
  DownloadTaskStatus status = DownloadTaskStatus.queued;
  String? taskId;
  int priority = 0;
  bool pauseRequested = false;
  bool cancelRequested = false;

  /// Chapter-image embedding outcome (visible in the download
  /// center / completion notice instead of failing silently).
  int imageTotal = 0;
  int imageFailed = 0;

  /// Fired on pause/cancel so in-flight chapter/cover/image requests
  /// stop immediately instead of running to completion. A fresh task
  /// object (hence a fresh token) is created for every run/resume.
  final CancelToken cancelToken = CancelToken();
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

  Future<void> acquire(int priority, {CancelToken? cancelToken}) async {
    if (cancelToken?.isCancelled ?? false) {
      throw SourceHttp.cancelException('download');
    }
    if (_active < _capacity() && _waiters.isEmpty) {
      _active++;
      return;
    }
    final completer = Completer<void>();
    final waiter = (priority, completer);
    _waiters.add(waiter);
    if (cancelToken == null) {
      await completer.future;
      return;
    }
    // Pause/cancel must also wake workers queued for a slot, not
    // only those already fetching.
    final granted = await Future.any<bool>([
      completer.future.then((_) => true),
      cancelToken.whenCancel.then((_) => false),
    ]);
    if (!granted) {
      if (_waiters.remove(waiter)) {
        // Never granted a slot; nothing to release.
      } else {
        // Granted at the same moment as cancellation: hand the slot
        // back so capacity accounting stays exact.
        release();
      }
      throw SourceHttp.cancelException('download');
    }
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

enum _ChapterOutcome { succeeded, failed, aborted }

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
  bool _recoveryDone = false;
  bool _recoveryRunning = false;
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
    bool acceptFailedAsIs = false,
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
        task,
        () => _run(task, source, book, info, chapters, container,
            acceptFailedAsIs: acceptFailedAsIs),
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

  void _requestPause(BookDownloadTask task) {
    if (!task.running || task.pauseRequested) return;
    task.pauseRequested = true;
    // Stop in-flight chapter/cover/image requests now; chapters
    // interrupted this way go back to pending, not failed.
    if (!task.cancelToken.isCancelled) task.cancelToken.cancel('paused');
  }

  void _requestCancel(BookDownloadTask task) {
    task.cancelRequested = true;
    if (!task.cancelToken.isCancelled) task.cancelToken.cancel('cancelled');
  }

  /// Pause a running task: in-flight requests are cancelled and the
  /// task settles into `paused` with chapter cache intact.
  void pause(String sourceUrl, String bookUrl) {
    final task = taskFor(sourceUrl, bookUrl);
    if (task != null) _requestPause(task);
  }

  void cancel(String sourceUrl, String bookUrl) {
    final task = taskFor(sourceUrl, bookUrl);
    if (task == null || !task.running) return;
    _requestCancel(task);
    // Still queued: drop it now instead of waiting for a slot.
    final before = _queue.length;
    _queue.removeWhere((job) => job.task == task);
    if (_queue.length != before) {
      task.running = false;
      task.status = DownloadTaskStatus.cancelled;
      task._tick(force: true);
      unawaited(DownloadNotification.remove(task.key));
      // Persist the cancel: a queued row left in the database
      // would be auto-resumed by startup recovery after a restart,
      // resurrecting a task the user cancelled.
      unawaited(() async {
        // Skip if the user already restarted this book: the row
        // now belongs to the new run.
        if (_tasks[task.key] == task) await _cancelPersisted(task.key);
      }());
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
    final running = taskFor(source.bookSourceUrl, book.bookUrl);
    if (running != null && running.running) return running;
    final key = downloadTaskKey(source.bookSourceUrl, book.bookUrl);
    final record = await _downloadDao.getByKey(key);
    if (record != null) {
      await _downloadDao.resetChapters(record.id,
          from: [DownloadChapterStatus.failed]);
    }
    return _start(source, book, info, chapters, container);
  }

  /// Invalidate pre-login cached content for one book after the
  /// user logs in: login-locked fragments in the legacy chapter
  /// cache and in this task's per-chapter cache files are dropped
  /// (rows reset to pending), and chapters that failed as
  /// login-required become retryable. Full chapters already
  /// downloaded are kept, so refreshing never forces a whole-book
  /// redownload. Returns the number of stale chapters cleared,
  /// or -1 while the book is downloading (cache is in use).
  Future<int> invalidateStaleCache(
      String sourceUrl, String bookUrl) async {
    final running = taskFor(sourceUrl, bookUrl);
    if (running != null && running.running) return -1;
    var cleared = await bookSourceDao.deleteStaleChapters(
        sourceUrl, isLockedChapterFragment);
    final record =
        await _downloadDao.getByKey(downloadTaskKey(sourceUrl, bookUrl));
    if (record == null) return cleared;
    var touched = false;
    for (final chapter in await _downloadDao.listChapters(record.id)) {
      var stale = chapter.status == DownloadChapterStatus.failed &&
          chapter.errorCode == 'login_required';
      if (!stale &&
          chapter.status == DownloadChapterStatus.succeeded &&
          chapter.cachePath != null) {
        try {
          final cached = await File(chapter.cachePath!).readAsString();
          stale = isLockedChapterFragment(cached);
        } catch (_) {
          // Cache file gone: the row would refetch anyway.
        }
      }
      if (!stale) continue;
      if (chapter.cachePath != null) {
        try {
          await File(chapter.cachePath!).delete();
        } catch (_) {}
      }
      chapter.status = DownloadChapterStatus.pending;
      chapter.cachePath = null;
      chapter.contentHash = null;
      chapter.contentLength = 0;
      chapter.errorCode = null;
      chapter.errorMessage = null;
      if (await _downloadDao.updateChapter(chapter)) {
        cleared++;
        touched = true;
      }
    }
    if (touched) await _downloadDao.syncProgressFromChapters(record);
    return cleared;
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
    _syncRecoverySchedule();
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
    bool acceptFailedAsIs = false,
  }) async {
    // Already running in this process: re-attaching must not reset
    // chapter rows under the live coordinator.
    final running = taskFor(record.sourceUrl, record.bookUrl);
    if (running != null && running.running) return true;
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
        priority: record.priority, acceptFailedAsIs: acceptFailedAsIs);
    return true;
  }

  /// User confirmed keeping a partially downloaded book: persist
  /// `user_confirmed_partial` first, then resume accepting the
  /// already-failed chapters as-is (succeeded chapters come from
  /// cache, so this goes straight to build/import).
  Future<bool> confirmPartialAndResume(
    DownloadTaskRecord record, {
    ProviderContainer? container,
  }) async {
    final ok = await _downloadDao.setUserConfirmedPartial(record.id, true);
    if (!ok) return false;
    record.userConfirmedPartial = true;
    return resumeRecord(record,
        container: container, acceptFailedAsIs: true);
  }

  /// Notification pause/resume/cancel. Also the consumer for
  /// actions persisted in SharedPreferences while the process was
  /// dead (see DownloadNotification.consumePendingActions), so a
  /// tap with no runtime task must still land on the persisted row.
  Future<void> _onNotificationAction(String action, String key) async {
    final task = _tasks[key];
    switch (action) {
      case 'pause':
        if (task != null && task.running) {
          _requestPause(task);
        } else {
          await _pausePersisted(key);
        }
      case 'cancel':
        if (task != null && task.running) {
          _requestCancel(task);
        } else {
          await _cancelPersisted(key);
        }
      case 'resume':
        await _resumeByKey(key);
    }
  }

  Future<DownloadTaskRecord?> _recordByKey(String key) async {
    final parts = key.split('\n');
    if (parts.length != 2) return null;
    return _downloadDao.getByKey(downloadTaskKey(parts[0], parts[1]));
  }

  Future<void> _resumeByKey(String key) async {
    final record = await _recordByKey(key);
    if (record != null &&
        record.status != DownloadTaskStatus.completed &&
        record.status != DownloadTaskStatus.completedPartial) {
      await resumeRecord(record);
    }
  }

  Future<void> _pausePersisted(String key) async {
    final record = await _recordByKey(key);
    if (record != null && !record.status.isTerminal) {
      // importing has no paused edge; leave it to settle.
      await _downloadDao.transition(record, DownloadTaskStatus.paused);
    }
    _syncRecoverySchedule();
  }

  Future<void> _cancelPersisted(String key) async {
    final record = await _recordByKey(key);
    if (record != null && !record.status.isTerminal) {
      final ok = await _downloadDao.transition(
          record, DownloadTaskStatus.cancelled);
      if (!ok && record.status == DownloadTaskStatus.importing) {
        // No cancelled edge out of importing: park it so recovery
        // does not auto-resume a task the user cancelled.
        await _downloadDao.transition(
            record, DownloadTaskStatus.waitingRetry,
            errorCode: 'cancelled', errorMessage: '下载已取消');
      }
    }
    await DownloadNotification.remove(key);
    _syncRecoverySchedule();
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

  int _recoverySyncSeq = 0;

  /// Keep the WorkManager / BOOT_COMPLETED recovery reminder in
  /// sync with unfinished work. Based on persisted tasks (not just
  /// runtime ones) so a task parked in waitingRetry by a killed
  /// process still reminds after reboot; user-paused and terminal
  /// tasks do not nag. A sequence guard stops a slow stale query
  /// from overwriting a newer sync.
  void _syncRecoverySchedule() {
    final seq = ++_recoverySyncSeq;
    unawaited(() async {
      final runtime =
          _tasks.values.where((t) => t.running && !t.finished).toList();
      var count = runtime.length;
      String? title =
          runtime.isEmpty ? null : '《${runtime.first.name}》';
      try {
        final persisted = await _downloadDao.listByStatuses(const [
          DownloadTaskStatus.queued,
          DownloadTaskStatus.preparing,
          DownloadTaskStatus.downloading,
          DownloadTaskStatus.building,
          DownloadTaskStatus.validating,
          DownloadTaskStatus.importing,
          DownloadTaskStatus.waitingRetry,
        ]);
        // waitingRetry rows the user must act on (partial confirm,
        // login, 403…) are not "interrupted": no reminder for them.
        final remindable = persisted.where((r) =>
            r.status != DownloadTaskStatus.waitingRetry ||
            r.errorCode == null ||
            !nonAutoResumeErrorCodes.contains(r.errorCode));
        if (remindable.length > count) {
          count = remindable.length;
          title = '《${remindable.first.bookName}》';
        }
      } catch (_) {
        // Runtime view above is still a useful fallback.
      }
      if (seq != _recoverySyncSeq) return;
      await DownloadNotification.scheduleRecovery(
        unfinished: count > 0,
        title: title,
        count: count,
      );
    }());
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

  /// Download-directory / temp-space management (download center
  /// entry): sizes plus confirmed cleanups. Active tasks and
  /// referenced temp EPUBs are never touched.
  Future<DownloadStorageManager> _storageManager() async {
    final docs = await getApplicationDocumentsDirectory();
    final tasks = await _downloadDao.listAll();
    final referenced = <String>{
      for (final t in tasks)
        if (t.epubTempPath != null && t.epubTempPath!.isNotEmpty)
          p.normalize(p.absolute(t.epubTempPath!)),
      for (final path in await bookSourceDao.listDownloadedEpubPaths())
        p.normalize(p.absolute(path)),
    };
    final activeIds = <String>{
      for (final t in _tasks.values)
        if (t.running && t.taskId != null) t.taskId!,
      for (final t in tasks)
        if (runtimeTaskFor(t)?.running ?? false) t.id,
    };
    return DownloadStorageManager(
      documentsPath: docs.path,
      referencedPaths: referenced,
      activeTaskIds: activeIds,
      completedTaskIds: {
        for (final t in tasks)
          if (t.status == DownloadTaskStatus.completed) t.id,
      },
    );
  }

  Future<DownloadStorageInfo> downloadStorageInfo() async =>
      (await _storageManager()).scan();

  Future<(int, int)> cleanupDownloadTempFiles() async =>
      (await _storageManager()).cleanupTempFiles();

  Future<(int, int)> cleanupCompletedDownloadCache() async =>
      (await _storageManager()).cleanupCompletedCache();

  /// Chapters of a persisted task, for the task detail page.
  Future<List<DownloadChapterRecord>> listChapters(
          DownloadTaskRecord record) =>
      _downloadDao.listChapters(record.id);

  /// Startup recovery scan. First consumes notification actions
  /// persisted while the process was dead (pause/cancel/resume taps
  /// must land before anything auto-resumes), then applies the
  /// recovery policy per task (see downloadRecoveryAction):
  /// interrupted / retryable-network tasks resume from chapter
  /// cache; tasks waiting on the user (partial confirmation,
  /// login, 403, storage, …) stay parked; an importing task whose
  /// book already reached the shelf settles without re-importing;
  /// a task with no chapter snapshot fails with a clear reason
  /// instead of sticking forever. Safe to call repeatedly; only
  /// the first call does the scan.
  Future<void> recoverInterrupted() async {
    // Pending notification actions are consumed on every call
    // (they can also arrive while alive-but-backgrounded); the
    // scan itself runs once.
    try {
      await DownloadNotification.consumePendingActions(
          _onNotificationAction);
    } catch (_) {}
    if (_recoveryDone || _recoveryRunning) return;
    _recoveryRunning = true;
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
      if (interrupted.isEmpty) {
        _recoveryDone = true;
        _syncRecoverySchedule();
        return;
      }
      final sources = await bookSourceDao.listSources();
      final byUrl = {for (final s in sources) s.bookSourceUrl: s};
      for (final record in interrupted) {
        if (taskFor(record.sourceUrl, record.bookUrl)?.running ?? false) {
          continue;
        }
        final chapterRecords = await _downloadDao.listChapters(record.id);
        // Chapters caught mid-download / cache files lost -> pending
        // (only meaningful when we may resume; harmless otherwise).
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
        int countOf(DownloadChapterStatus st) =>
            chapterRecords.where((c) => c.status == st).length;
        // Idempotent importing: final_book_id, or the source_books
        // link written right after import, proves the book landed.
        String? libraryBookId = record.finalBookId;
        if ((libraryBookId == null || libraryBookId.isEmpty) &&
            record.status == DownloadTaskStatus.importing) {
          libraryBookId = await bookSourceDao.getLibraryBookId(
              record.sourceUrl, record.bookUrl);
        }
        var hasLibraryBook = false;
        final libraryId = int.tryParse(libraryBookId ?? '');
        if (libraryId != null) {
          try {
            hasLibraryBook =
                !(await bookDao.selectBookById(libraryId)).isDeleted;
          } catch (_) {
            hasLibraryBook = false; // shelf copy gone: re-import
          }
        }
        final action = downloadRecoveryAction(
          status: record.status,
          errorCode: record.errorCode,
          chapterCount: chapterRecords.length,
          succeededChapters: countOf(DownloadChapterStatus.succeeded),
          failedChapters: countOf(DownloadChapterStatus.failed),
          pendingChapters: countOf(DownloadChapterStatus.pending),
          hasLibraryBook: hasLibraryBook,
        );
        switch (action) {
          case DownloadRecoveryAction.settleImported:
            final failed = countOf(DownloadChapterStatus.failed);
            final tempEpub = record.epubTempPath;
            await _downloadDao.transition(
              record,
              failed == 0
                  ? DownloadTaskStatus.completed
                  : DownloadTaskStatus.completedPartial,
              finalBookId: libraryBookId,
              clearEpubTempPath: true,
            );
            if (tempEpub != null) {
              await _deleteQuietly(File(tempEpub));
            }
            await DownloadNotification.remove(
                keyOf(record.sourceUrl, record.bookUrl));
            continue;
          case DownloadRecoveryAction.failNoChapters:
            await _downloadDao.transition(record, DownloadTaskStatus.failed,
                errorCode: 'no_chapters',
                errorMessage: '没有可恢复的章节记录，请重新下载');
            await DownloadNotification.remove(
                keyOf(record.sourceUrl, record.bookUrl));
            continue;
          case DownloadRecoveryAction.waitForUser:
            // Parked for a human decision; visible in the download
            // center with its Chinese reason. No auto-resume, no
            // resident notification. Move active-looking rows to
            // waitingRetry first: left as downloading/importing, a
            // later manual resume would be refused by upsertTask
            // (active rows are not reset) and the task would stick.
            if (record.status != DownloadTaskStatus.waitingRetry) {
              await _downloadDao.transition(
                record,
                DownloadTaskStatus.waitingRetry,
                errorCode: record.errorCode ?? 'all_chapters_failed',
                errorMessage: record.errorMessage ??
                    '全部章节下载失败，未加入书架，可重试失败章节',
              );
            }
            await DownloadNotification.remove(
                keyOf(record.sourceUrl, record.bookUrl));
            continue;
          case DownloadRecoveryAction.resume:
            break;
        }
        final source = byUrl[record.sourceUrl];
        if (source == null) {
          await _downloadDao.transition(record, DownloadTaskStatus.failed,
              errorCode: 'source_deleted',
              errorMessage: '书源已删除，无法恢复下载');
          continue;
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
        // Move back to a resumable state (persisted, so the upsert in
        // _run may reset it to queued); queued tasks already are.
        if (record.status != DownloadTaskStatus.queued) {
          await _downloadDao.transition(
              record, DownloadTaskStatus.waitingRetry,
              errorCode: record.errorCode,
              errorMessage: record.errorMessage);
        }
        _start(source, book, info, chapters, null,
            priority: record.priority);
      }
      _recoveryDone = true;
    } catch (_) {
      // Recovery must never block app startup. _recoveryDone stays
      // false so a later call (e.g. after the database is ready)
      // can retry the scan instead of losing recovery for the
      // whole process lifetime.
    } finally {
      _recoveryRunning = false;
      _syncRecoverySchedule();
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
    ProviderContainer? container, {
    bool acceptFailedAsIs = false,
  }) async {
    DownloadTaskRecord? record;
    // Serializes progress writes so updated_at (the optimistic-lock
    // version) advances in order and is current at transitions.
    var progressChain = Future<void>.value();
    void queueProgress(DownloadTaskRecord rec) {
      progressChain = progressChain.then((_) async {
        try {
          await _downloadDao.updateProgress(rec);
        } catch (_) {
          // Progress persistence must not kill the download; the
          // chapter rows remain the counting truth.
        }
      });
    }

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
      DownloadTaskRecord rec = record!;
      task.taskId = rec.id;
      _syncRecoverySchedule();
      if (rec.status != DownloadTaskStatus.queued) {
        // upsertTask refused to reset an active row. Within this
        // process _start already re-attaches to a live coordinator
        // for the same book, so an active row here is stale (the
        // previous run died / was parked without a runtime task):
        // park it to waitingRetry and upsert once more instead of
        // leaving the task stuck in downloading/importing forever.
        final parked = await _downloadDao.transition(
            rec, DownloadTaskStatus.waitingRetry,
            errorCode: rec.errorCode, errorMessage: rec.errorMessage);
        if (parked) {
          rec.totalChapters = chapters.length;
          rec.priority = task.priority;
          rec = await _downloadDao.upsertTask(rec);
          record = rec;
          task.taskId = rec.id;
        }
        if (rec.status != DownloadTaskStatus.queued) {
          task.status = rec.status;
          return;
        }
      }
      if (!await _setStatus(task, rec, DownloadTaskStatus.preparing)) {
        return; // state changed under us; database truth wins
      }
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
      if (!await _setStatus(task, rec, DownloadTaskStatus.downloading)) {
        return;
      }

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
            task.skipped++;
          } else if (acceptFailedAsIs &&
              chapterRecord?.status == DownloadChapterStatus.failed) {
            // User confirmed the partial book: keep the failure
            // placeholder instead of refetching known-bad chapters.
            results[i] = DownloadedChapter(
                title: chapter.title,
                content: '（本章下载失败：${chapterRecord?.errorMessage ?? '未知错误'}）');
            task.failed++;
            task.failedTitles.add(chapter.title);
          } else {
            (DownloadedChapter, _ChapterOutcome) outcome;
            try {
              outcome = await _fetchChapter(
                  task, source, chapter, chapterRecord, cacheDir);
            } catch (e) {
              // DAO/cache errors inside a chapter fetch fail that
              // chapter (retryable from the center), not the whole
              // book download.
              if (task.cancelRequested || task.pauseRequested) {
                continue;
              }
              final code = classifyDownloadError(e);
              final message = chineseDownloadErrorMessage(code, e);
              task.failedTitles.add(chapter.title);
              if (chapterRecord != null) {
                chapterRecord.status = DownloadChapterStatus.failed;
                chapterRecord.errorCode = code;
                chapterRecord.errorMessage = message;
                try {
                  await _downloadDao.updateChapter(chapterRecord);
                } catch (_) {}
              }
              outcome = (
                DownloadedChapter(
                    title: chapter.title,
                    content: '（本章下载失败：$message）'),
                _ChapterOutcome.failed
              );
            }
            results[i] = outcome.$1;
            if (outcome.$2 == _ChapterOutcome.aborted) {
              // Interrupted by pause/cancel: not done, not failed;
              // the chapter row is back to pending for resume.
              continue;
            } else if (outcome.$2 == _ChapterOutcome.succeeded) {
              task.succeeded++;
            } else {
              task.failed++;
            }
          }
          task.done++;
          rec.completedChapters = task.succeeded;
          rec.failedChapters = task.failed;
          rec.skippedChapters = task.skipped;
          queueProgress(rec);
          task._tick(force: task.done >= task.total);
          if (task.done % 5 == 0 || task.done >= task.total) {
            _notifyTask(task);
          }
        }
      }

      // Fetch the cover alongside chapters; failure never blocks.
      final coverFuture = _fetchCover(source, book, info, task.cancelToken);
      await Future.wait(List.generate(
          min(concurrency, max(1, chapters.length)), (_) => worker()));
      final cover = await coverFuture;
      await progressChain;
      // Chapter rows are the counting truth (downloading leftovers
      // from an interrupted run are reset below on pause/cancel).
      await _downloadDao.syncProgressFromChapters(rec);
      task.succeeded = rec.completedChapters;
      task.failed = rec.failedChapters;
      task.skipped = rec.skippedChapters;

      if (task.cancelRequested) {
        await _downloadDao.resetChapters(rec.id,
            from: [DownloadChapterStatus.downloading]);
        await DownloadNotification.remove(task.key);
        await _setStatus(task, rec, DownloadTaskStatus.cancelled);
        sourceToast('《${task.name}》下载已取消');
        return;
      }
      if (task.pauseRequested) {
        await _downloadDao.resetChapters(rec.id,
            from: [DownloadChapterStatus.downloading]);
        await _setStatus(task, rec, DownloadTaskStatus.paused);
        _notifyTask(task, paused: true);
        return;
      }

      // --- Import decision (V2 plan 4.2): never import a book with
      // no succeeded chapter; a partial book needs the user's
      // confirmation (user_confirmed_partial) first. ---
      final decision = evaluateDownloadImport(
        succeededChapters: task.succeeded,
        failedChapters: task.failed,
        userConfirmedPartial: rec.userConfirmedPartial,
      );
      if (decision == DownloadImportDecision.allFailed) {
        final message = chapters.isEmpty || task.failed == 0
            ? '没有可下载的章节，未加入书架'
            : '全部章节下载失败（${task.failed} 章），未加入书架，可重试失败章节';
        await _setStatus(task, rec, DownloadTaskStatus.waitingRetry,
            errorCode: 'all_chapters_failed', errorMessage: message);
        await DownloadNotification.remove(task.key);
        unawaited(DownloadNotification.showComplete(
          key: task.key,
          title: '《${task.name}》下载失败',
          text: DownloadNotification.completeText(
              total: task.total, failed: task.failed, error: message),
        ));
        sourceToast('《${task.name}》$message');
        return;
      }
      if (decision == DownloadImportDecision.needsPartialConfirmation) {
        final message =
            '${task.failed} 章下载失败，成功 ${task.succeeded} 章。'
            '可在下载中心确认部分入库，或重试失败章节';
        await _setStatus(task, rec, DownloadTaskStatus.waitingRetry,
            errorCode: 'partial_confirmation_required',
            errorMessage: message);
        await DownloadNotification.remove(task.key);
        unawaited(DownloadNotification.showComplete(
          key: task.key,
          title: '《${task.name}》部分章节失败',
          text: DownloadNotification.completeText(
              total: task.total, failed: task.failed, error: message),
        ));
        sourceToast('《${task.name}》$message');
        return;
      }

      if (!await _setStatus(task, rec, DownloadTaskStatus.building)) {
        return;
      }
      // V2: fetch chapter images for embedding (bounded
      // concurrency; a failed image leaves a visible placeholder
      // in the book and is counted on the task, never silently
      // dropped and never blocking the chapter). Pause/cancel
      // stops this phase too via the task token.
      final imageResult =
          await _fetchChapterImages(source, book, results, task.cancelToken);
      final epubImages = imageResult.images;
      task.imageTotal = imageResult.total;
      task.imageFailed = imageResult.failed;
      task._tick(force: true);
      if (task.cancelRequested || task.pauseRequested) {
        if (task.cancelRequested) {
          await DownloadNotification.remove(task.key);
          await _setStatus(task, rec, DownloadTaskStatus.cancelled);
          sourceToast('《${task.name}》下载已取消');
        } else {
          await _setStatus(task, rec, DownloadTaskStatus.paused);
          _notifyTask(task, paused: true);
        }
        return;
      }
      // Safe-point check helper for the build/validate phase:
      // pause/cancel tapped while building must not be ignored
      // all the way into the bookshelf import.
      Future<bool> settleIfPauseOrCancel() async {
        if (task.cancelRequested) {
          await DownloadNotification.remove(task.key);
          await _setStatus(task, rec, DownloadTaskStatus.cancelled);
          sourceToast('《${task.name}》下载已取消');
          return true;
        }
        if (task.pauseRequested) {
          await _setStatus(task, rec, DownloadTaskStatus.paused);
          _notifyTask(task, paused: true);
          return true;
        }
        return false;
      }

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

      if (await settleIfPauseOrCancel()) return;
      // --- Validate before import (V2); never import a broken EPUB ---
      if (!await _setStatus(task, rec, DownloadTaskStatus.validating)) {
        return;
      }
      final validation =
          EpubValidator.validate(bytes, expectedChapters: chapters.length);
      if (!validation.ok) {
        throw StateError('EPUB 校验失败: ${validation.message}');
      }
      if (await settleIfPauseOrCancel()) return;

      final dir = await getApplicationDocumentsDirectory();
      var safeName = task.name
          .replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1F\x7F]'), '_')
          .trim();
      // Keep the temp filename well under filesystem limits and
      // never empty / dot-only.
      safeName = String.fromCharCodes(safeName.runes.take(60)).trim();
      if (safeName.replaceAll(RegExp(r'[._\s]'), '').isEmpty) {
        safeName = 'book';
      }
      // Unique temp name per task: concurrent same-name books cannot
      // overwrite each other's EPUB. Write to .partial first, then
      // atomically rename within the same directory, so a killed
      // process never leaves a truncated .epub that looks complete.
      final file = File(p.join(
          dir.path, '$safeName-${rec.id.substring(0, 8)}.epub'));
      final partialFile = File('${file.path}.partial');
      final writeWarning = await StorageSpace.warningIfLow(bytes.length);
      if (writeWarning != null) throw StateError(writeWarning);
      await partialFile.writeAsBytes(bytes, flush: true);
      if (await file.exists()) await file.delete();
      await partialFile.rename(file.path);
      rec.epubTempPath = file.path;
      await bookSourceDao.upsertSourceBook(
        sourceUrl: source.bookSourceUrl,
        bookUrl: book.bookUrl,
        tocUrl: info.tocUrl,
        name: info.name,
        author: info.author,
        coverUrl: info.coverUrl.isNotEmpty ? info.coverUrl : book.coverUrl,
        downloadedChapters: task.succeeded,
        totalChapters: chapters.length,
        epubPath: file.path,
      );
      if (!await _setStatus(task, rec, DownloadTaskStatus.importing,
          epubTempPath: file.path)) {
        return;
      }
      // Unified import pipeline (LocalImportService), same as
      // local files: streaming fingerprint, EPUB validation, and
      // the bookshelf id returned directly — no md5 polling. On a
      // re-download / partial补齐 / importing recovery, hand the
      // import the existing library row (final_book_id, else the
      // source_books link) so it updates that book instead of
      // creating a duplicate; saveBook's md5 lookup is the last
      // idempotency net. A failed import throws, keeping the temp
      // EPUB + chapter cache for retry.
      Book? existingBook;
      // final_book_id first, then the source_books link: a stale
      // final_book_id (book deleted since) must not hide a valid
      // link, or the re-download creates a duplicate.
      final candidateIds = <String?>[
        rec.finalBookId,
        await bookSourceDao.getLibraryBookId(
            source.bookSourceUrl, book.bookUrl),
      ];
      for (final candidate in candidateIds) {
        final existingId = int.tryParse(candidate ?? '');
        if (existingId == null) continue;
        try {
          final found = await bookDao.selectBookById(existingId);
          if (!found.isDeleted) {
            existingBook = found;
            break;
          }
        } catch (_) {
          // Library row gone; try the next candidate / import new.
        }
      }
      final importResult = await LocalImportService.importFile(
        file,
        importMetadata: (prepared, md5) =>
            getBookMetadata(prepared, md5: md5, book: existingBook),
      );
      final libraryBookId = '${importResult.bookId}';
      await bookSourceDao.linkSourceBookToLibrary(
        sourceUrl: source.bookSourceUrl,
        bookUrl: book.bookUrl,
        libraryBookId: libraryBookId,
        downloadTaskId: rec.id,
        downloadStatus:
            task.failed == 0 ? 'completed' : 'completed_partial',
        clearEpubPath: true,
      );
      try {
        container?.read(bookListProvider.notifier).refresh();
      } catch (_) {
        // The import already committed; a UI refresh failure must
        // not turn it into a reported download failure.
      }
      task.finished = true;
      final settled = await _setStatus(
        task,
        rec,
        task.failed == 0
            ? DownloadTaskStatus.completed
            : DownloadTaskStatus.completedPartial,
        finalBookId: libraryBookId,
        clearEpubTempPath: true,
        // Image failures stay visible after restart (download
        // center / detail), not just in the completion toast.
        errorCode: task.imageFailed > 0 ? 'image_download_failed' : null,
        errorMessage: task.imageFailed > 0
            ? '${task.imageTotal} 张章节图片中 ${task.imageFailed} 张下载失败，'
                '书中对应位置已留占位'
            : null,
      );
      // Import succeeded and the library owns its copy now: clean up
      // the temp EPUB/.partial regardless of the final transition.
      await _deleteQuietly(file);
      await _deleteQuietly(partialFile);
      if (!settled) return;
      await DownloadNotification.remove(task.key);
      unawaited(DownloadNotification.showComplete(
        key: task.key,
        title: '《${task.name}》${task.failed == 0 ? '下载完成' : '部分完成'}',
        text: DownloadNotification.completeText(
            total: task.total,
            failed: task.failed,
            imageFailed: task.imageFailed),
      ));
      sourceToast(task.failed == 0
          ? '《${task.name}》已下载并加入书架'
              '${task.imageFailed > 0 ? '，${task.imageFailed} 张图片下载失败' : ''}'
          : '《${task.name}》已加入书架，${task.failed} 章下载失败'
              '${task.imageFailed > 0 ? '，${task.imageFailed} 张图片下载失败' : ''}');
    } catch (e) {
      // Stored/displayed errors are Chinese, classified by code;
      // the raw exception is kept only as parenthesized detail.
      final errorCode = classifyDownloadError(e);
      final errorMessage = chineseDownloadErrorMessage(errorCode, e);
      task.error = errorMessage;
      if (record != null) {
        // Keep chapter cache + temp EPUB; task can be retried/recovered.
        await _downloadDao.resetChapters(record.id,
            from: [DownloadChapterStatus.downloading]);
        if (task.cancelRequested) {
          final ok = await _downloadDao.transition(
              record, DownloadTaskStatus.cancelled);
          if (!ok &&
              record.status != DownloadTaskStatus.completed &&
              record.status != DownloadTaskStatus.completedPartial &&
              record.status != DownloadTaskStatus.cancelled) {
            // e.g. importing has no cancelled edge; park retryable
            // instead of leaving the row stuck in importing.
            await _downloadDao.transition(
                record, DownloadTaskStatus.waitingRetry,
                errorCode: 'cancelled', errorMessage: '下载已取消');
          }
        } else if (task.pauseRequested) {
          final ok = await _downloadDao.transition(
              record, DownloadTaskStatus.paused);
          if (!ok) {
            await _downloadDao.transition(
                record, DownloadTaskStatus.waitingRetry,
                errorCode: errorCode, errorMessage: errorMessage);
          }
        } else {
          final ok = await _downloadDao.transition(
              record, DownloadTaskStatus.waitingRetry,
              errorCode: errorCode, errorMessage: errorMessage);
          if (!ok &&
              record.status != DownloadTaskStatus.completed &&
              record.status != DownloadTaskStatus.completedPartial &&
              record.status != DownloadTaskStatus.cancelled) {
            await _downloadDao.transition(record, DownloadTaskStatus.failed,
                errorCode: errorCode, errorMessage: errorMessage);
          }
        }
        task.status = record.status;
      }
      await DownloadNotification.remove(task.key);
      if (!task.cancelRequested && !task.pauseRequested) {
        unawaited(DownloadNotification.showComplete(
          key: task.key,
          title: '《${task.name}》下载失败',
          text: DownloadNotification.completeText(
              total: task.total, failed: task.failed, error: errorMessage),
        ));
        sourceToast('《${task.name}》下载失败：$errorMessage');
      }
    } finally {
      task.running = false;
      task._tick(force: true);
      _syncRecoverySchedule();
    }
  }

  static Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  /// Transition + mirror onto the runtime task. Returns false when
  /// the persisted state changed under us (optimistic lock lost);
  /// callers on the build/import path must stop instead of
  /// overwriting another coordinator's decision.
  Future<bool> _setStatus(
    BookDownloadTask task,
    DownloadTaskRecord record,
    DownloadTaskStatus next, {
    String? epubTempPath,
    String? finalBookId,
    bool clearEpubTempPath = false,
    String? errorCode,
    String? errorMessage,
  }) async {
    final ok = await _downloadDao.transition(record, next,
        epubTempPath: epubTempPath,
        finalBookId: finalBookId,
        clearEpubTempPath: clearEpubTempPath,
        errorCode: errorCode,
        errorMessage: errorMessage);
    task.status = record.status;
    task._tick(force: true);
    if (ok && task.running && next != DownloadTaskStatus.paused) {
      _notifyTask(task);
    }
    return ok;
  }

  /// At most this many chapter images download at once (chapter
  /// text already used the global/per-source gates; images are a
  /// separate bounded pool so a picture-heavy book cannot stampede
  /// the source or starve other books).
  static const int imageConcurrency = 3;

  Future<({List<EpubImage> images, int total, int failed})>
      _fetchChapterImages(
    BookSource source,
    SearchBook book,
    List<DownloadedChapter?> results,
    CancelToken cancelToken,
  ) async {
    final allUrls = <String>[];
    final seen = <String>{};
    for (final chapter in results) {
      if (chapter == null) continue;
      for (final m
          in chapterImageMarkerRegExp.allMatches(chapter.content)) {
        if (seen.add(m.group(1)!)) allUrls.add(m.group(1)!);
      }
    }
    // Fetch at most 200; the rest still count in total/failed so
    // the placeholder chapters are reported, not silently dropped.
    final urls = allUrls.take(200).toList();
    final images = <EpubImage>[];
    var failed = allUrls.length - urls.length;
    var nextIndex = 0;

    Future<void> worker() async {
      while (true) {
        if (cancelToken.isCancelled) return;
        final i = nextIndex++;
        if (i >= urls.length) return;
        final url = urls[i];
        try {
          final bytes = await bookSourceHttp.fetchImageBytes(
            url,
            referer: book.bookUrl,
            sourceOrigin: source.bookSourceUrl,
            cancelToken: cancelToken,
          );
          if (bytes == null ||
              bytes.length < 100 ||
              bytes.length > 10 * 1024 * 1024) {
            failed++;
            continue;
          }
          final ext = _imageExt(bytes);
          if (ext == null) {
            failed++;
            continue;
          }
          images.add(EpubImage(sourceUrl: url, bytes: bytes, ext: ext));
        } catch (_) {
          // Counted, not silent: the builder leaves a visible
          // placeholder and the task reports the failure count.
          // (A pause/cancel abort is not counted as a failure.)
          if (!cancelToken.isCancelled) failed++;
        }
      }
    }

    await Future.wait(List.generate(
        min(imageConcurrency, max(1, urls.length)), (_) => worker()));
    return (images: images, total: allUrls.length, failed: failed);
  }

  /// Download the cover image to embed in the EPUB. Tries the detail
  /// cover first, then the search/explore cover. Any failure returns
  /// null so the book still downloads without a cover.
  Future<(Uint8List, String)?> _fetchCover(BookSource source,
      SearchBook book, SourceBookInfo info, CancelToken cancelToken) async {
    final candidates = <String>{
      if (info.coverUrl.trim().isNotEmpty) info.coverUrl.trim(),
      if (book.coverUrl.trim().isNotEmpty) book.coverUrl.trim(),
    };
    for (var url in candidates) {
      try {
        Uint8List bytes;
        if (url.startsWith('data:')) {
          final comma = url.indexOf(',');
          if (comma < 0) continue;
          bytes = base64Decode(url.substring(comma + 1));
        } else {
          // Parse ,{...} request options (headers etc.) instead of
          // dropping them, and resolve relative / protocol-relative
          // cover URLs against the book page — the old code skipped
          // anything not starting with http(s)://, so those books
          // were downloaded with no cover at all.
          final analyzed = AnalyzeUrl.parse(url, baseUrl: book.bookUrl);
          var resolved = analyzed.url.trim();
          if (resolved.startsWith('//')) {
            final scheme = Uri.tryParse(book.bookUrl)?.scheme;
            resolved = '${scheme == 'http' ? 'http' : 'https'}:$resolved';
          } else if (!resolved.startsWith('http://') &&
              !resolved.startsWith('https://')) {
            resolved = AnalyzeUrl.resolve(
                book.bookUrl.isNotEmpty
                    ? book.bookUrl
                    : source.bookSourceUrl,
                resolved);
          }
          if (!resolved.startsWith('http://') &&
              !resolved.startsWith('https://')) {
            continue;
          }
          final fetched = await bookSourceHttp.fetchImageBytes(
            resolved,
            headers: analyzed.headers,
            referer: book.bookUrl,
            sourceOrigin: source.bookSourceUrl,
            cancelToken: cancelToken,
          );
          if (fetched == null) continue;
          bytes = fetched;
        }
        final ext = _imageExt(bytes);
        if (ext != null &&
            bytes.length > 100 &&
            bytes.length <= 10 * 1024 * 1024) {
          return (bytes, ext);
        }
      } catch (e) {
        // Try the next candidate; log so a coverless download is
        // diagnosable instead of silent.
        AnxLog.warning('cover fetch failed for ${book.name}: $e');
      }
    }
    if (candidates.isNotEmpty) {
      AnxLog.warning(
          'cover fetch gave up for ${book.name}: ${candidates.length} candidate(s)');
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

  Future<(DownloadedChapter, _ChapterOutcome)> _fetchChapter(
    BookDownloadTask task,
    BookSource source,
    SourceChapter chapter,
    DownloadChapterRecord? chapterRecord,
    Directory cacheDir,
  ) async {
    DownloadedChapter placeholder(String message) =>
        DownloadedChapter(title: chapter.title, content: message);
    // 1) Persisted per-task cache file (hash-verified).
    if (chapterRecord?.status == DownloadChapterStatus.succeeded &&
        chapterRecord?.cachePath != null) {
      try {
        final cached = await File(chapterRecord!.cachePath!).readAsString();
        // A login-locked fragment cached before login is not a
        // succeeded chapter: fall through and refetch it now that
        // the session may exist.
        if (cached.trim().isNotEmpty &&
            !isLockedChapterFragment(cached) &&
            (chapterRecord.contentHash == null ||
                sha256.convert(utf8.encode(cached)).toString() ==
                    chapterRecord.contentHash)) {
          return (
            DownloadedChapter(title: chapter.title, content: cached),
            _ChapterOutcome.succeeded
          );
        }
      } catch (_) {
        // Fall through to refetch.
      }
    }
    // 2) Legacy chapter_cache table (empty rows count as a miss).
    var text =
        await bookSourceDao.getChapter(source.bookSourceUrl, chapter.url);
    if (text != null && text.trim().isEmpty) text = null;
    if (text != null && isLockedChapterFragment(text)) {
      // Fetched anonymously before login and cached forever: drop
      // it so this download refetches with the login session.
      text = null;
      try {
        await bookSourceDao.deleteChapter(
            source.bookSourceUrl, chapter.url);
      } catch (_) {}
    }
    if (text == null) {
      // Claim the chapter row as downloading before any network work
      // so persisted counts show what is actually in flight.
      if (chapterRecord != null) {
        await _downloadDao.markChapterDownloading(chapterRecord);
      }
      Object? lastError;
      var aborted = false;
      // Classified retry with exponential backoff + jitter (V2 plan
      // 4.7): timeouts/server errors retry, rule/login/empty don't.
      // Global + per-source gates bound real network concurrency;
      // cache hits above never consume a slot. Pause/cancel fires
      // task.cancelToken, which reaches the gates, the content fetch
      // (HTTP + JS) and the retry backoff.
      var attempt = 0;
      while (true) {
        attempt++;
        var globalAcquired = false;
        var sourceAcquired = false;
        try {
          await _globalGate.acquire(task.priority,
              cancelToken: task.cancelToken);
          globalAcquired = true;
          await _gateFor(source.bookSourceUrl)
              .acquire(task.priority, cancelToken: task.cancelToken);
          sourceAcquired = true;
          text = await bookSourceService.content(source, chapter.url,
              cancelToken: task.cancelToken);
        } catch (e) {
          lastError = e;
          text = null;
          aborted = task.cancelToken.isCancelled ||
              (e is DioException && CancelToken.isCancel(e));
        } finally {
          if (sourceAcquired) _gateFor(source.bookSourceUrl).release();
          if (globalAcquired) _globalGate.release();
        }
        if (aborted) break;
        if (text != null && text.trim().isEmpty) {
          lastError = StateError('正文为空');
          text = null;
        }
        if (text != null && isLockedChapterFragment(text)) {
          // Still locked: fail as login_required (no auto-retry,
          // never cached) instead of building a fragment book that
          // keeps serving the fragment after the user logs in.
          lastError = StateError('正文仍是锁定片段：请确认已登录该书源且账号有网页阅读权益后重试');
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
        // Backoff that wakes immediately on pause/cancel.
        final delay = downloadRetryDelay(code, attempt,
            jitter: Random().nextDouble());
        await Future.any<void>([
          Future<void>.delayed(delay),
          task.cancelToken.whenCancel.then((_) {}),
        ]);
        if (task.cancelToken.isCancelled) {
          aborted = true;
          break;
        }
      }
      if (aborted) {
        // Interrupted, not failed: back to pending for resume, no
        // retry-count or error recorded against the chapter.
        if (chapterRecord != null) {
          chapterRecord.status = DownloadChapterStatus.pending;
          chapterRecord.errorCode = null;
          chapterRecord.errorMessage = null;
          await _downloadDao.updateChapter(chapterRecord,
              expectedStatuses: [DownloadChapterStatus.downloading]);
        }
        return (placeholder(''), _ChapterOutcome.aborted);
      }
      if (text == null) {
        task.failedTitles.add(chapter.title);
        if (chapterRecord != null) {
          chapterRecord.status = DownloadChapterStatus.failed;
          chapterRecord.retryCount++;
          chapterRecord.errorCode =
              classifyDownloadError(lastError ?? 'unknown');
          chapterRecord.errorMessage = chineseDownloadErrorMessage(
              chapterRecord.errorCode!, lastError ?? 'unknown');
          await _downloadDao.updateChapter(chapterRecord);
        }
        return (
          placeholder(
              '（本章下载失败：${chapterRecord?.errorMessage ?? chineseDownloadErrorMessage(classifyDownloadError(lastError ?? 'unknown'), lastError ?? 'unknown')}）'),
          _ChapterOutcome.failed
        );
      }
    }
    // Persist to per-task cache file (atomic .partial + rename) and
    // mark the chapter row succeeded even if the cache write fails,
    // so persisted counts never under-report a fetched chapter.
    if (chapterRecord != null) {
      try {
        final name =
            '${(chapterRecord.chapterIndex + 1).toString().padLeft(6, '0')}.txt';
        final file = File(p.join(cacheDir.path, name));
        final partial = File('${file.path}.partial');
        await partial.writeAsString(text, flush: true);
        if (await file.exists()) await file.delete();
        await partial.rename(file.path);
        chapterRecord.cachePath = file.path;
        chapterRecord.contentHash =
            sha256.convert(utf8.encode(text)).toString();
      } catch (_) {
        // Cache persistence failure must not fail the chapter itself;
        // resume will refetch because cachePath stays unset/stale.
        chapterRecord.cachePath = null;
        chapterRecord.contentHash = null;
      }
      chapterRecord.contentLength = text.length;
      chapterRecord.status = DownloadChapterStatus.succeeded;
      chapterRecord.errorCode = null;
      chapterRecord.errorMessage = null;
      try {
        await _downloadDao.updateChapter(chapterRecord);
      } catch (_) {}
    }
    return (
      DownloadedChapter(title: chapter.title, content: text),
      _ChapterOutcome.succeeded
    );
  }
}

final bookDownloadManager = BookDownloadManager.instance;
