// [book-source] Independent sqflite database (source.db), three tables.
import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import '../../utils/get_path/databases_path.dart';
import '../models/book_source.dart';

class BookSourceDao {
  Database? _db;

  Future<Database> get db async {
    if (_db != null) return _db!;
    // Live beside app_database.db so the app backup (which packs the
    // databases directory) includes book sources, and a restored backup
    // generation brings its own source.db with it.
    final dbDir = await getAnxDataBasesPath();
    await Directory(dbDir).create(recursive: true);
    final path = p.join(dbDir, 'source.db');
    if (!await File(path).exists()) {
      // Migrate the pre-backup location (documents root); keep the
      // original file untouched.
      final legacy = p.join(
          (await getApplicationDocumentsDirectory()).path, 'source.db');
      if (legacy != path && await File(legacy).exists()) {
        await File(legacy).copy(path);
        final wal = File('$legacy-wal');
        if (await wal.exists()) await wal.copy('$path-wal');
      }
    }
    _db = await openDatabase(
      path,
      version: 3,
      onCreate: (db, _) async {
        await db.execute('''
CREATE TABLE book_sources(
  url TEXT PRIMARY KEY, name TEXT, group_name TEXT,
  enabled INTEGER DEFAULT 1, sort INTEGER DEFAULT 0,
  json TEXT NOT NULL, updated_at INTEGER)''');
        await db.execute('''
CREATE TABLE source_books(
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  source_url TEXT, book_url TEXT, toc_url TEXT,
  name TEXT, author TEXT, cover_url TEXT,
  downloaded_chapters INTEGER DEFAULT 0,
  total_chapters INTEGER DEFAULT 0,
  epub_path TEXT, anx_book_id TEXT,
  library_book_id TEXT, download_task_id TEXT,
  download_status TEXT, last_downloaded_at INTEGER,
  updated_at INTEGER, UNIQUE(source_url, book_url))''');
        await db.execute('''
CREATE TABLE chapter_cache(
  source_url TEXT, chapter_url TEXT, title TEXT,
  content TEXT, fetched_at INTEGER,
  PRIMARY KEY(source_url, chapter_url))''');
        await _createV2(db);
      },
      onUpgrade: (db, oldVersion, newVersion) async {
        if (oldVersion < 3) await _createV2(db);
      },
      onOpen: (db) async => _createV2(db),
    );
    return _db!;
  }


  /// V2 tables + source_books link columns. Idempotent so a partially
  /// migrated database can re-run it safely.
  static Future<void> _createV2(Database db) async {
    await db.execute('''
CREATE TABLE IF NOT EXISTS download_tasks(
  id TEXT PRIMARY KEY, task_key TEXT UNIQUE NOT NULL,
  source_url TEXT, source_name TEXT, book_url TEXT,
  book_name TEXT, author TEXT, cover_url TEXT, intro TEXT, toc_url TEXT,
  status TEXT NOT NULL DEFAULT 'queued',
  total_chapters INTEGER DEFAULT 0, completed_chapters INTEGER DEFAULT 0,
  failed_chapters INTEGER DEFAULT 0, skipped_chapters INTEGER DEFAULT 0,
  current_chapter_index INTEGER DEFAULT 0, downloaded_bytes INTEGER DEFAULT 0,
  epub_temp_path TEXT, final_book_id TEXT,
  error_code TEXT, error_message TEXT,
  created_at INTEGER, updated_at INTEGER, started_at INTEGER,
  finished_at INTEGER, retry_count INTEGER DEFAULT 0,
  user_confirmed_partial INTEGER DEFAULT 0,
  priority INTEGER DEFAULT 0)''');
    await db.execute('''
CREATE TABLE IF NOT EXISTS download_chapters(
  id TEXT PRIMARY KEY, task_id TEXT NOT NULL,
  chapter_index INTEGER NOT NULL, chapter_url TEXT, chapter_title TEXT,
  is_volume INTEGER DEFAULT 0, is_vip INTEGER DEFAULT 0,
  status TEXT NOT NULL DEFAULT 'pending',
  cache_path TEXT, content_hash TEXT, content_length INTEGER DEFAULT 0,
  retry_count INTEGER DEFAULT 0, error_code TEXT, error_message TEXT,
  started_at INTEGER, finished_at INTEGER, updated_at INTEGER,
  UNIQUE(task_id, chapter_index))''');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_dt_status ON download_tasks(status, updated_at)');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_dt_source_book ON download_tasks(source_url, book_url)');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_dc_task_status ON download_chapters(task_id, status)');
    final cols = await db.rawQuery('PRAGMA table_info(source_books)');
    final names = cols.map((c) => c['name'] as String).toSet();
    for (final col in const {
      'library_book_id': 'TEXT',
      'download_task_id': 'TEXT',
      'download_status': 'TEXT',
      'last_downloaded_at': 'INTEGER',
    }.entries) {
      if (!names.contains(col.key)) {
        await db.execute(
            'ALTER TABLE source_books ADD COLUMN ${col.key} ${col.value}');
      }
    }
    final taskCols = await db.rawQuery('PRAGMA table_info(download_tasks)');
    if (!taskCols.any((c) => c['name'] == 'priority')) {
      await db.execute(
          'ALTER TABLE download_tasks ADD COLUMN priority INTEGER DEFAULT 0');
    }
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_dt_priority ON download_tasks(priority DESC, updated_at ASC)');
  }

  Future<List<String>> listDownloadedEpubPaths() async {
    final database = await db;
    final rows = await database.query('source_books',
        columns: ['epub_path'], where: 'epub_path IS NOT NULL');
    return rows
        .map((r) => r['epub_path'] as String?)
        .whereType<String>()
        .where((e) => e.isNotEmpty)
        .toList();
  }

  /// Bookshelf id previously linked for this source book, if any.
  /// Used to make import idempotent: a task that died in
  /// `importing` after the book landed (but before final_book_id
  /// was written) settles against this id instead of re-importing.
  Future<String?> getLibraryBookId(String sourceUrl, String bookUrl) async {
    final database = await db;
    final rows = await database.query('source_books',
        columns: ['library_book_id'],
        where: 'source_url = ? AND book_url = ?',
        whereArgs: [sourceUrl, bookUrl],
        limit: 1);
    if (rows.isEmpty) return null;
    final id = rows.first['library_book_id'] as String?;
    return (id == null || id.isEmpty) ? null : id;
  }

  /// Cover URL recorded for a library book downloaded from a
  /// source, if any. Lets the bookshelf heal a missing cover by
  /// re-fetching it even when the EPUB itself has none embedded
  /// (cover fetch failed during that download).
  Future<({String coverUrl, String bookUrl, String sourceUrl})?>
      coverInfoForLibraryBook(int libraryBookId) async {
    final database = await db;
    final rows = await database.query('source_books',
        columns: ['cover_url', 'book_url', 'source_url'],
        where: 'library_book_id = ?',
        whereArgs: ['$libraryBookId'],
        limit: 1);
    if (rows.isEmpty) return null;
    final coverUrl = rows.first['cover_url'] as String? ?? '';
    if (coverUrl.trim().isEmpty) return null;
    return (
      coverUrl: coverUrl.trim(),
      bookUrl: rows.first['book_url'] as String? ?? '',
      sourceUrl: rows.first['source_url'] as String? ?? '',
    );
  }

  /// Link a downloaded source book to its library record (V2).
  Future<void> linkSourceBookToLibrary({
    required String sourceUrl,
    required String bookUrl,
    required String libraryBookId,
    String? downloadTaskId,
    String downloadStatus = 'completed',
    bool clearEpubPath = false,
  }) async {
    final database = await db;
    final now = DateTime.now().millisecondsSinceEpoch;
    // Single upsert statement: no read-then-write window in which a
    // concurrent download could lose the library link. The library
    // now owns the book file, so the temp EPUB path can be cleared
    // once the temp file itself is cleaned up after import.
    try {
      await database.rawInsert(
      '''
INSERT INTO source_books(
  source_url, book_url, library_book_id, anx_book_id,
  download_task_id, download_status, last_downloaded_at, updated_at)
VALUES(?, ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(source_url, book_url) DO UPDATE SET
  library_book_id = excluded.library_book_id,
  anx_book_id = excluded.anx_book_id,
  download_task_id = COALESCE(excluded.download_task_id, download_task_id),
  download_status = excluded.download_status,
  last_downloaded_at = excluded.last_downloaded_at,
  updated_at = excluded.updated_at
  ${clearEpubPath ? ', epub_path = NULL' : ''}
''',
      [
        sourceUrl,
        bookUrl,
        libraryBookId,
        libraryBookId,
        downloadTaskId,
        downloadStatus,
        now,
        now,
      ],
      );
    } on DatabaseException {
      // Legacy source_books without the UNIQUE(source_url, book_url)
      // constraint cannot use ON CONFLICT; fall back to update/insert.
      final updated = await database.update(
        'source_books',
        {
          'library_book_id': libraryBookId,
          'anx_book_id': libraryBookId,
          if (downloadTaskId != null) 'download_task_id': downloadTaskId,
          'download_status': downloadStatus,
          'last_downloaded_at': now,
          'updated_at': now,
          if (clearEpubPath) 'epub_path': null,
        },
        where: 'source_url = ? AND book_url = ?',
        whereArgs: [sourceUrl, bookUrl],
      );
      if (updated == 0) {
        await database.insert('source_books', {
          'source_url': sourceUrl,
          'book_url': bookUrl,
          'library_book_id': libraryBookId,
          'anx_book_id': libraryBookId,
          'download_task_id': downloadTaskId,
          'download_status': downloadStatus,
          'last_downloaded_at': now,
          'updated_at': now,
        });
      }
    }
  }

  Future<void> upsertSources(List<BookSource> sources) async {
    final database = await db;
    final batch = database.batch();
    for (final s in sources) {
      batch.insert(
        'book_sources',
        {
          'url': s.bookSourceUrl, 'name': s.bookSourceName,
          'group_name': s.bookSourceGroup, 'enabled': s.enabled ? 1 : 0,
          'sort': s.customOrder, 'json': jsonEncode(s.toJson()),
          'updated_at': DateTime.now().millisecondsSinceEpoch,
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
    await batch.commit(noResult: true);
  }

  Future<List<BookSource>> listSources({bool onlyEnabled = false}) async {
    final database = await db;
    final rows = await database.query('book_sources',
        where: onlyEnabled ? 'enabled = 1' : null,
        orderBy: 'sort ASC, name ASC');
    return rows
        .map((r) => BookSource.fromJson(
            jsonDecode(r['json'] as String) as Map<String, dynamic>))
        .toList();
  }

  Future<void> setEnabled(String url, bool enabled) async {
    final database = await db;
    await database.update('book_sources', {'enabled': enabled ? 1 : 0},
        where: 'url = ?', whereArgs: [url]);
  }

  Future<void> deleteSource(String url) async {
    final database = await db;
    await database.delete('book_sources', where: 'url = ?', whereArgs: [url]);
  }

  /// Atomic upsert (single statement, no read-then-replace window):
  /// metadata columns are refreshed while an existing library link
  /// (library_book_id / download_task_id / download_status) survives
  /// a re-download unless explicitly replaced.
  Future<void> upsertSourceBook({
    required String sourceUrl, required String bookUrl, String tocUrl = '',
    String name = '', String author = '', String coverUrl = '',
    int downloadedChapters = 0, int totalChapters = 0,
    String? epubPath, String? anxBookId,
  }) async {
    final database = await db;
    final now = DateTime.now().millisecondsSinceEpoch;
    try {
      await database.rawInsert(
        '''
INSERT INTO source_books(
  source_url, book_url, toc_url, name, author, cover_url,
  downloaded_chapters, total_chapters, epub_path, anx_book_id, updated_at)
VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(source_url, book_url) DO UPDATE SET
  toc_url = excluded.toc_url,
  name = excluded.name,
  author = excluded.author,
  cover_url = excluded.cover_url,
  downloaded_chapters = excluded.downloaded_chapters,
  total_chapters = excluded.total_chapters,
  epub_path = excluded.epub_path,
  anx_book_id = COALESCE(excluded.anx_book_id, anx_book_id),
  updated_at = excluded.updated_at
''',
        [
          sourceUrl, bookUrl, tocUrl, name, author, coverUrl,
          downloadedChapters, totalChapters, epubPath, anxBookId, now,
        ],
      );
    } on DatabaseException {
      final prev = await getSourceBook(sourceUrl, bookUrl);
      await database.insert(
        'source_books',
        {
          'source_url': sourceUrl, 'book_url': bookUrl, 'toc_url': tocUrl,
          'name': name, 'author': author, 'cover_url': coverUrl,
          'downloaded_chapters': downloadedChapters,
          'total_chapters': totalChapters, 'epub_path': epubPath,
          'anx_book_id': anxBookId ?? prev?['anx_book_id'],
          'library_book_id': prev?['library_book_id'],
          'download_task_id': prev?['download_task_id'],
          'download_status': prev?['download_status'],
          'last_downloaded_at': prev?['last_downloaded_at'],
          'updated_at': now,
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
  }

  Future<Map<String, Object?>?> getSourceBook(
      String sourceUrl, String bookUrl) async {
    final database = await db;
    final rows = await database.query('source_books',
        where: 'source_url = ? AND book_url = ?',
        whereArgs: [sourceUrl, bookUrl], limit: 1);
    return rows.isEmpty ? null : rows.first;
  }

  Future<void> putChapter(String sourceUrl, String chapterUrl, String title,
      String content) async {
    final database = await db;
    await database.insert(
      'chapter_cache',
      {
        'source_url': sourceUrl, 'chapter_url': chapterUrl, 'title': title,
        'content': content,
        'fetched_at': DateTime.now().millisecondsSinceEpoch,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<String?> getChapter(String sourceUrl, String chapterUrl) async {
    final database = await db;
    final rows = await database.query('chapter_cache',
        columns: ['content'],
        where: 'source_url = ? AND chapter_url = ?',
        whereArgs: [sourceUrl, chapterUrl], limit: 1);
    return rows.isEmpty ? null : rows.first['content'] as String?;
  }

  /// Drop one cached chapter (e.g. a login-locked fragment fetched
  /// anonymously) so the next download refetches it.
  Future<void> deleteChapter(String sourceUrl, String chapterUrl) async {
    final database = await db;
    await database.delete('chapter_cache',
        where: 'source_url = ? AND chapter_url = ?',
        whereArgs: [sourceUrl, chapterUrl]);
  }

  /// Drop cached chapters of [sourceUrl] whose content matches
  /// [isStale] (login-locked fragments fetched before login), so
  /// the next fetch goes to the network with the current login
  /// session instead of serving the anonymous fragment forever.
  /// Returns how many rows were dropped.
  Future<int> deleteStaleChapters(
      String sourceUrl, bool Function(String content) isStale) async {
    final database = await db;
    final rows = await database.query('chapter_cache',
        columns: ['chapter_url', 'content'],
        where: 'source_url = ?',
        whereArgs: [sourceUrl]);
    var dropped = 0;
    for (final row in rows) {
      final content = row['content'] as String? ?? '';
      if (!isStale(content)) continue;
      dropped += await database.delete('chapter_cache',
          where: 'source_url = ? AND chapter_url = ?',
          whereArgs: [sourceUrl, row['chapter_url']]);
    }
    return dropped;
  }

  Future<void> clearChapterCache(String sourceUrl) async {
    final database = await db;
    await database.delete('chapter_cache',
        where: 'source_url = ?', whereArgs: [sourceUrl]);
  }
}
