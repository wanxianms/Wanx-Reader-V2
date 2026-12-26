// [book-source] V2 download task/chapter DAO over source.db.
import 'package:sqflite/sqflite.dart';

import '../models/download_task.dart';
import 'book_source_dao.dart';

class DownloadDao {
  DownloadDao(this._sourceDao);
  final BookSourceDao _sourceDao;

  Future<Database> get _db => _sourceDao.db;
  static int get _now => DateTime.now().millisecondsSinceEpoch;

  /// Statuses in which a task is actively being run by a coordinator;
  /// a duplicate upsert must not reset such a task back to queued.
  static const _activeStatuses = {
    DownloadTaskStatus.preparing,
    DownloadTaskStatus.downloading,
    DownloadTaskStatus.building,
    DownloadTaskStatus.validating,
    DownloadTaskStatus.importing,
  };

  /// Idempotent create: same source+book reuses the task row (resetting a
  /// terminal/failed task back to queued for a fresh run). Optimistic
  /// locking: the reset only applies to the row version that was read
  /// (`updated_at` match); on a concurrent write the row is re-read and
  /// the decision retried once. A task that is actively running is
  /// returned unchanged so a duplicate start/recovery cannot reset it.
  /// `user_confirmed_partial` is preserved across resets (the confirm
  /// flow sets it, then resumes); it is cleared only when the previous
  /// run completed in full.
  Future<DownloadTaskRecord> upsertTask(DownloadTaskRecord t) async {
    final db = await _db;
    for (var attempt = 0; attempt < 3; attempt++) {
      final existing = await getByKey(t.taskKey);
      if (existing == null) {
        final now = _now;
        try {
          await db.insert('download_tasks', {
            'id': t.id,
            'task_key': t.taskKey,
            'source_url': t.sourceUrl,
            'source_name': t.sourceName,
            'book_url': t.bookUrl,
            'book_name': t.bookName,
            'author': t.author,
            'cover_url': t.coverUrl,
            'intro': t.intro,
            'toc_url': t.tocUrl,
            'status': DownloadTaskStatus.queued.dbValue,
            'total_chapters': t.totalChapters,
            'priority': t.priority,
            'user_confirmed_partial': t.userConfirmedPartial ? 1 : 0,
            'created_at': now,
            'updated_at': now,
          });
        } on DatabaseException {
          // Concurrent insert won the task_key race; re-read and merge.
          continue;
        }
        return t
          ..status = DownloadTaskStatus.queued
          ..updatedAt = now;
      }
      if (_activeStatuses.contains(existing.status)) return existing;
      final now = _now;
      final clearConfirmation =
          existing.status == DownloadTaskStatus.completed;
      final updated = await db.update(
        'download_tasks',
        {
          'source_name': t.sourceName,
          'book_name': t.bookName,
          'author': t.author,
          'cover_url': t.coverUrl,
          'intro': t.intro,
          'toc_url': t.tocUrl,
          'total_chapters': t.totalChapters,
          'status': DownloadTaskStatus.queued.dbValue,
          'error_code': null,
          'error_message': null,
          'priority': t.priority,
          'retry_count': existing.retryCount + 1,
          if (clearConfirmation) 'user_confirmed_partial': 0,
          'updated_at': now,
        },
        where: 'id = ? AND updated_at = ? AND status = ?',
        whereArgs: [existing.id, existing.updatedAt, existing.status.dbValue],
      );
      if (updated == 0) continue; // lost the optimistic-lock race; re-read
      return existing
        ..status = DownloadTaskStatus.queued
        ..totalChapters = t.totalChapters
        ..priority = t.priority
        ..errorCode = null
        ..errorMessage = null
        ..userConfirmedPartial =
            clearConfirmation ? false : existing.userConfirmedPartial
        ..retryCount += 1
        ..updatedAt = now;
    }
    // Still contended after a retry: return the current truth rather
    // than clobbering another writer.
    final current = await getByKey(t.taskKey);
    if (current != null) return current;
    throw StateError('下载任务创建冲突，请重试');
  }

  Future<DownloadTaskRecord?> getByKey(String taskKey) async {
    final db = await _db;
    final rows = await db.query('download_tasks',
        where: 'task_key = ?', whereArgs: [taskKey], limit: 1);
    if (rows.isNotEmpty) return DownloadTaskRecord.fromMap(rows.first);
    // Legacy rows keyed by the un-normalized URL: match by the
    // canonical identity so a re-download reuses the old row instead
    // of creating a duplicate task for the same book.
    final all = await db.query('download_tasks',
        orderBy: 'priority DESC, updated_at DESC');
    for (final row in all) {
      final record = DownloadTaskRecord.fromMap(row);
      if (downloadTaskKey(record.sourceUrl, record.bookUrl) == taskKey) {
        return record;
      }
    }
    return null;
  }

  Future<List<DownloadTaskRecord>> listByStatuses(
      List<DownloadTaskStatus> statuses) async {
    if (statuses.isEmpty) return [];
    final db = await _db;
    final marks = List.filled(statuses.length, '?').join(',');
    final rows = await db.query('download_tasks',
        where: 'status IN ($marks)',
        whereArgs: statuses.map((s) => s.dbValue).toList(),
        orderBy: 'priority DESC, updated_at ASC');
    return dedupeDownloadTasks(rows.map(DownloadTaskRecord.fromMap).toList());
  }

  /// Transition with state-machine validation + optimistic locking.
  /// The write only lands if the row is still in the status (and at
  /// the `updated_at` version) this record was read at. If only the
  /// version moved (progress/priority writes) the transition retries
  /// once against the fresh version; if the status itself changed
  /// (another coordinator paused/cancelled/completed the task) the
  /// record is synced to the database truth and false is returned —
  /// the caller must not proceed as if its transition happened.
  Future<bool> transition(
    DownloadTaskRecord t,
    DownloadTaskStatus next, {
    String? errorCode,
    String? errorMessage,
    String? epubTempPath,
    String? finalBookId,
    bool clearEpubTempPath = false,
    bool? userConfirmedPartial,
  }) async {
    if (!t.status.canTransitionTo(next)) return false;
    final db = await _db;
    for (var attempt = 0; attempt < 3; attempt++) {
      // Strictly greater than the version we read: millisecond
      // resolution alone lets two writes in the same ms share a
      // version, defeating the optimistic lock.
      final now = _now > t.updatedAt ? _now : t.updatedAt + 1;
      final updated = await db.update(
        'download_tasks',
        {
          'status': next.dbValue,
          'error_code': errorCode,
          'error_message': errorMessage,
          if (epubTempPath != null) 'epub_temp_path': epubTempPath,
          if (clearEpubTempPath) 'epub_temp_path': null,
          if (finalBookId != null) 'final_book_id': finalBookId,
          if (userConfirmedPartial != null)
            'user_confirmed_partial': userConfirmedPartial ? 1 : 0,
          if (next == DownloadTaskStatus.downloading) 'started_at': now,
          if (next.isTerminal || next == DownloadTaskStatus.failed)
            'finished_at': now,
          'updated_at': now,
        },
        where: t.updatedAt > 0
            ? 'id = ? AND status = ? AND updated_at = ?'
            : 'id = ? AND status = ?',
        whereArgs: t.updatedAt > 0
            ? [t.id, t.status.dbValue, t.updatedAt]
            : [t.id, t.status.dbValue],
      );
      if (updated > 0) {
        t.status = next;
        t.errorCode = errorCode;
        t.errorMessage = errorMessage;
        if (epubTempPath != null) t.epubTempPath = epubTempPath;
        if (clearEpubTempPath) t.epubTempPath = null;
        if (finalBookId != null) t.finalBookId = finalBookId;
        if (userConfirmedPartial != null) {
          t.userConfirmedPartial = userConfirmedPartial;
        }
        t.updatedAt = now;
        return true;
      }
      // Lost the race: re-read. Same status = only the version moved
      // (progress/priority); retry with the fresh version. Different
      // status = someone else drove the task; sync and give up.
      final fresh = await getByKey(t.taskKey);
      if (fresh == null) return false;
      final expected = t.status;
      _syncFrom(t, fresh);
      if (fresh.status != expected) return false;
    }
    return false;
  }

  static void _syncFrom(DownloadTaskRecord t, DownloadTaskRecord fresh) {
    t.status = fresh.status;
    t.totalChapters = fresh.totalChapters;
    t.completedChapters = fresh.completedChapters;
    t.failedChapters = fresh.failedChapters;
    t.skippedChapters = fresh.skippedChapters;
    t.epubTempPath = fresh.epubTempPath;
    t.finalBookId = fresh.finalBookId;
    t.errorCode = fresh.errorCode;
    t.errorMessage = fresh.errorMessage;
    t.retryCount = fresh.retryCount;
    t.userConfirmedPartial = fresh.userConfirmedPartial;
    t.priority = fresh.priority;
    t.updatedAt = fresh.updatedAt;
  }

  /// Persist progress counts. Monotonic guard: a stale in-flight
  /// progress write (older timestamp) never overwrites a newer one,
  /// and terminal/cancelled tasks keep their final counts.
  Future<void> updateProgress(DownloadTaskRecord t) async {
    final db = await _db;
    for (var attempt = 0; attempt < 2; attempt++) {
      final now = _now > t.updatedAt ? _now : t.updatedAt + 1;
      final updated = await db.update(
        'download_tasks',
        {
          'completed_chapters': t.completedChapters,
          'failed_chapters': t.failedChapters,
          'skipped_chapters': t.skippedChapters,
          'total_chapters': t.totalChapters,
          'updated_at': now,
        },
        // Only the version this record was read at (or an older row)
        // may be overwritten directly; the previous guard compared
        // against wall-clock now and therefore always passed.
        where: "id = ? AND updated_at <= ? AND status NOT IN "
            "('completed', 'completed_partial', 'cancelled')",
        whereArgs: [t.id, t.updatedAt > 0 ? t.updatedAt : now],
      );
      if (updated > 0) {
        if (now > t.updatedAt) t.updatedAt = now;
        return;
      }
      // Version moved under us (e.g. a priority change bumps
      // updated_at): adopt the fresh version and retry once so
      // progress persistence does not stall for the rest of the run.
      // Terminal rows keep their final counts and are not retried.
      final fresh = await getByKey(t.taskKey);
      if (fresh == null ||
          fresh.status == DownloadTaskStatus.completed ||
          fresh.status == DownloadTaskStatus.completedPartial ||
          fresh.status == DownloadTaskStatus.cancelled) {
        return;
      }
      t.updatedAt = fresh.updatedAt;
    }
  }

  /// Record (or clear) the user's confirmation to keep a partially
  /// downloaded book. Returns false if the task row is gone.
  Future<bool> setUserConfirmedPartial(String taskId, bool confirmed) async {
    final db = await _db;
    final updated = await db.update(
      'download_tasks',
      {
        'user_confirmed_partial': confirmed ? 1 : 0,
        'updated_at': _now,
      },
      where: 'id = ?',
      whereArgs: [taskId],
    );
    return updated > 0;
  }

  /// Chapter counts by status, straight from download_chapters (the
  /// source of truth for downloading/succeeded/failed tallies).
  Future<Map<DownloadChapterStatus, int>> countChapters(String taskId) async {
    final db = await _db;
    final rows = await db.rawQuery(
      'SELECT status, COUNT(*) AS c FROM download_chapters '
      'WHERE task_id = ? GROUP BY status',
      [taskId],
    );
    return {
      for (final r in rows)
        DownloadChapterStatus.fromDb(r['status'] as String?):
            (r['c'] as int?) ?? 0,
    };
  }

  /// Recompute the task row's completed/failed/skipped counts from
  /// the chapter rows and mirror them onto [t].
  Future<Map<DownloadChapterStatus, int>> syncProgressFromChapters(
      DownloadTaskRecord t) async {
    final counts = await countChapters(t.id);
    t.completedChapters = counts[DownloadChapterStatus.succeeded] ?? 0;
    t.failedChapters = counts[DownloadChapterStatus.failed] ?? 0;
    t.skippedChapters = counts[DownloadChapterStatus.skipped] ?? 0;
    await updateProgress(t);
    return counts;
  }

  /// Snapshot the TOC. Existing succeeded chapters keep their cache and
  /// failed chapters keep their failure marker when index+url still
  /// match; everything else resets to pending (volumes to skipped).
  Future<void> snapshotChapters(
      String taskId, List<DownloadChapterRecord> chapters) async {
    final db = await _db;
    final old = await listChapters(taskId);
    final oldByIndex = {for (final c in old) c.chapterIndex: c};
    await db.transaction((txn) async {
      await txn
          .delete('download_chapters', where: 'task_id = ?', whereArgs: [taskId]);
      final batch = txn.batch();
      for (final c in chapters) {
        final prev = oldByIndex[c.chapterIndex];
        final sameChapter = prev != null && prev.chapterUrl == c.chapterUrl;
        final keep = sameChapter &&
            prev?.status == DownloadChapterStatus.succeeded &&
            prev?.cachePath != null;
        // Keep the failed marker/error across a resume snapshot: the
        // coordinator decides whether to refetch it or (after the user
        // confirmed a partial book) accept it as-is.
        final keepFailed = sameChapter &&
            prev?.status == DownloadChapterStatus.failed &&
            !c.isVolume &&
            c.chapterUrl.isNotEmpty;
        batch.insert('download_chapters', {
          'id': '$taskId:${c.chapterIndex}',
          'task_id': taskId,
          'chapter_index': c.chapterIndex,
          'chapter_url': c.chapterUrl,
          'chapter_title': c.chapterTitle,
          'is_volume': c.isVolume ? 1 : 0,
          'is_vip': c.isVip ? 1 : 0,
          'status': keep
              ? DownloadChapterStatus.succeeded.name
              : keepFailed
                  ? DownloadChapterStatus.failed.name
                  : (c.isVolume || c.chapterUrl.isEmpty)
                      ? DownloadChapterStatus.skipped.name
                      : DownloadChapterStatus.pending.name,
          'cache_path': keep ? prev?.cachePath : null,
          'content_hash': keep ? prev?.contentHash : null,
          'content_length': keep ? (prev?.contentLength ?? 0) : 0,
          'retry_count': (keep || keepFailed) ? (prev?.retryCount ?? 0) : 0,
          'error_code': keepFailed ? prev?.errorCode : null,
          'error_message': keepFailed ? prev?.errorMessage : null,
          'updated_at': _now,
        });
      }
      await batch.commit(noResult: true);
    });
  }

  Future<List<DownloadChapterRecord>> listChapters(String taskId) async {
    final db = await _db;
    final rows = await db.query('download_chapters',
        where: 'task_id = ?', whereArgs: [taskId], orderBy: 'chapter_index ASC');
    return rows.map(DownloadChapterRecord.fromMap).toList();
  }

  /// Update one chapter row. With [expectedStatuses] the write is a
  /// compare-and-swap: it only lands if the row is still in one of
  /// those statuses, so two workers/coordinators cannot both claim
  /// or overwrite the same chapter. Returns whether it landed.
  Future<bool> updateChapter(DownloadChapterRecord c,
      {List<DownloadChapterStatus>? expectedStatuses}) async {
    final db = await _db;
    final now = _now;
    final guard = expectedStatuses == null || expectedStatuses.isEmpty
        ? ''
        : ' AND status IN (${List.filled(expectedStatuses.length, '?').join(',')})';
    final updated = await db.update(
      'download_chapters',
      {
        'status': c.status.name,
        'cache_path': c.cachePath,
        'content_hash': c.contentHash,
        'content_length': c.contentLength,
        'retry_count': c.retryCount,
        'error_code': c.errorCode,
        'error_message': c.errorMessage,
        if (c.status == DownloadChapterStatus.downloading)
          'started_at': now,
        if (c.status == DownloadChapterStatus.succeeded ||
            c.status == DownloadChapterStatus.failed)
          'finished_at': now,
        'updated_at': now,
      },
      where: 'task_id = ? AND chapter_index = ?$guard',
      whereArgs: [
        c.taskId,
        c.chapterIndex,
        ...?expectedStatuses?.map((e) => e.name),
      ],
    );
    return updated > 0;
  }

  /// Claim a chapter for downloading (pending/failed -> downloading).
  /// Returns false when another worker already claimed/finished it
  /// (downloading is deliberately not claimable), so the
  /// downloading count in the database stays truthful.
  Future<bool> markChapterDownloading(DownloadChapterRecord c) async {
    final previous = c.status;
    c.status = DownloadChapterStatus.downloading;
    final ok = await updateChapter(c, expectedStatuses: const [
      DownloadChapterStatus.pending,
      DownloadChapterStatus.failed,
    ]);
    if (!ok) c.status = previous;
    return ok;
  }

  Future<List<DownloadTaskRecord>> listAll() async {
    final db = await _db;
    final rows =
        await db.query('download_tasks', orderBy: 'priority DESC, updated_at DESC');
    // One card per book: legacy duplicate rows collapse here so the
    // filter counts and the list always agree.
    return dedupeDownloadTasks(rows.map(DownloadTaskRecord.fromMap).toList());
  }

  Future<void> setPriority(String taskId, int priority) async {
    final db = await _db;
    await db.update('download_tasks',
        {'priority': priority.clamp(-10, 10), 'updated_at': _now},
        where: 'id = ?', whereArgs: [taskId]);
  }

  Future<void> deleteTask(String taskId) async {
    final db = await _db;
    // Delete every duplicate row for the same book too, otherwise
    // the collapsed duplicates would resurface after deletion.
    final rows = await db.query('download_tasks');
    final all = rows.map(DownloadTaskRecord.fromMap).toList();
    final target = all.where((r) => r.id == taskId).firstOrNull;
    final ids = target == null
        ? [taskId]
        : all
            .where((r) =>
                dedupeDownloadTasks([target, r]).length == 1)
            .map((r) => r.id)
            .toList();
    await db.transaction((txn) async {
      for (final id in ids) {
        await txn.delete('download_chapters',
            where: 'task_id = ?', whereArgs: [id]);
        await txn
            .delete('download_tasks', where: 'id = ?', whereArgs: [id]);
      }
    });
  }

  /// Reset failed/downloading chapters to pending for retry/recovery.
  Future<int> resetChapters(String taskId,
      {required List<DownloadChapterStatus> from}) async {
    if (from.isEmpty) return 0;
    final db = await _db;
    final marks = List.filled(from.length, '?').join(',');
    return db.update(
      'download_chapters',
      {
        'status': DownloadChapterStatus.pending.name,
        'error_code': null,
        'error_message': null,
        'updated_at': _now,
      },
      where: 'task_id = ? AND status IN ($marks)',
      whereArgs: [taskId, ...from.map((s) => s.name)],
    );
  }
}
