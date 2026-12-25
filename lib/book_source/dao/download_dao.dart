// [book-source] V2 download task/chapter DAO over source.db.
import 'package:sqflite/sqflite.dart';

import '../models/download_task.dart';
import 'book_source_dao.dart';

class DownloadDao {
  DownloadDao(this._sourceDao);
  final BookSourceDao _sourceDao;

  Future<Database> get _db => _sourceDao.db;
  static int get _now => DateTime.now().millisecondsSinceEpoch;

  /// Idempotent create: same source+book reuses the task row (resetting a
  /// terminal/failed task back to queued for a fresh run).
  Future<DownloadTaskRecord> upsertTask(DownloadTaskRecord t) async {
    final db = await _db;
    final existing = await getByKey(t.taskKey);
    if (existing == null) {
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
        'created_at': _now,
        'updated_at': _now,
      });
      return t..status = DownloadTaskStatus.queued;
    }
    await db.update(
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
        'updated_at': _now,
      },
      where: 'id = ?',
      whereArgs: [existing.id],
    );
    return existing
      ..status = DownloadTaskStatus.queued
      ..totalChapters = t.totalChapters
      ..retryCount += 1;
  }

  Future<DownloadTaskRecord?> getByKey(String taskKey) async {
    final db = await _db;
    final rows = await db.query('download_tasks',
        where: 'task_key = ?', whereArgs: [taskKey], limit: 1);
    return rows.isEmpty ? null : DownloadTaskRecord.fromMap(rows.first);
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
    return rows.map(DownloadTaskRecord.fromMap).toList();
  }

  /// Transition with state-machine validation. Returns false (no write)
  /// on an illegal transition instead of corrupting state.
  Future<bool> transition(
    DownloadTaskRecord t,
    DownloadTaskStatus next, {
    String? errorCode,
    String? errorMessage,
    String? epubTempPath,
    String? finalBookId,
  }) async {
    if (!t.status.canTransitionTo(next)) return false;
    final db = await _db;
    await db.update(
      'download_tasks',
      {
        'status': next.dbValue,
        'error_code': errorCode,
        'error_message': errorMessage,
        if (epubTempPath != null) 'epub_temp_path': epubTempPath,
        if (finalBookId != null) 'final_book_id': finalBookId,
        if (next == DownloadTaskStatus.downloading) 'started_at': _now,
        if (next.isTerminal || next == DownloadTaskStatus.failed)
          'finished_at': _now,
        'updated_at': _now,
      },
      where: 'id = ?',
      whereArgs: [t.id],
    );
    t.status = next;
    t.errorCode = errorCode;
    t.errorMessage = errorMessage;
    if (epubTempPath != null) t.epubTempPath = epubTempPath;
    if (finalBookId != null) t.finalBookId = finalBookId;
    return true;
  }

  Future<void> updateProgress(DownloadTaskRecord t) async {
    final db = await _db;
    await db.update(
      'download_tasks',
      {
        'completed_chapters': t.completedChapters,
        'failed_chapters': t.failedChapters,
        'skipped_chapters': t.skippedChapters,
        'total_chapters': t.totalChapters,
        'updated_at': _now,
      },
      where: 'id = ?',
      whereArgs: [t.id],
    );
  }

  /// Snapshot the TOC. Existing succeeded chapters keep their cache when
  /// index+url still match; everything else resets to pending.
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
        final keep = prev != null &&
            prev.chapterUrl == c.chapterUrl &&
            prev.status == DownloadChapterStatus.succeeded &&
            prev.cachePath != null;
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
              : (c.isVolume || c.chapterUrl.isEmpty)
                  ? DownloadChapterStatus.skipped.name
                  : DownloadChapterStatus.pending.name,
          'cache_path': keep ? prev?.cachePath : null,
          'content_hash': keep ? prev?.contentHash : null,
          'content_length': keep ? (prev?.contentLength ?? 0) : 0,
          'retry_count': keep ? (prev?.retryCount ?? 0) : 0,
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

  Future<void> updateChapter(DownloadChapterRecord c) async {
    final db = await _db;
    await db.update(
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
          'started_at': _now,
        if (c.status == DownloadChapterStatus.succeeded ||
            c.status == DownloadChapterStatus.failed)
          'finished_at': _now,
        'updated_at': _now,
      },
      where: 'task_id = ? AND chapter_index = ?',
      whereArgs: [c.taskId, c.chapterIndex],
    );
  }

  Future<List<DownloadTaskRecord>> listAll() async {
    final db = await _db;
    final rows =
        await db.query('download_tasks', orderBy: 'priority DESC, updated_at DESC');
    return rows.map(DownloadTaskRecord.fromMap).toList();
  }

  Future<void> setPriority(String taskId, int priority) async {
    final db = await _db;
    await db.update('download_tasks',
        {'priority': priority.clamp(-10, 10), 'updated_at': _now},
        where: 'id = ?', whereArgs: [taskId]);
  }

  Future<void> deleteTask(String taskId) async {
    final db = await _db;
    await db.transaction((txn) async {
      await txn.delete('download_chapters',
          where: 'task_id = ?', whereArgs: [taskId]);
      await txn
          .delete('download_tasks', where: 'id = ?', whereArgs: [taskId]);
    });
  }

  /// Reset failed/downloading chapters to pending for retry/recovery.
  Future<int> resetChapters(String taskId,
      {required List<DownloadChapterStatus> from}) async {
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
