// [book-source] V2 bookshelf batch operations: export selected book
// files as one ZIP and batch soft-delete (same semantics as the
// single-book delete: mark deleted, remove local file + cover).
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as p;

import 'package:anx_reader/dao/book.dart' show bookDao;
import 'package:anx_reader/models/book.dart';

class BatchExportResult {
  const BatchExportResult({
    required this.file,
    required this.exported,
    required this.missingTitles,
  });
  final File file;
  final int exported;
  final List<String> missingTitles;
}

/// Safe ZIP entry name for a book file; de-duplicated by caller.
String batchExportEntryName(Book book) {
  final ext = p.extension(book.filePath);
  var base = book.title.trim();
  if (base.isEmpty) base = p.basenameWithoutExtension(book.filePath);
  base = base.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
  if (book.author.trim().isNotEmpty) {
    base = '$base - ${book.author.trim().replaceAll(RegExp(r'[\\/:*?"<>|]'), '_')}';
  }
  return '$base$ext';
}

/// Zip the local files of [books] into [outputPath]. Books whose file
/// is missing are skipped and reported, never abort the whole export.
Future<BatchExportResult> exportBooksToZip(
    List<Book> books, String outputPath) async {
  final encoder = ZipFileEncoder();
  encoder.create(outputPath);
  final used = <String>{};
  final missing = <String>[];
  var exported = 0;
  try {
    for (final book in books) {
      final file = File(book.fileFullPath);
      if (!await file.exists() || await file.length() == 0) {
        missing.add(book.title);
        continue;
      }
      var name = batchExportEntryName(book);
      if (!used.add(name.toLowerCase())) {
        final ext = p.extension(name);
        final stem = p.basenameWithoutExtension(name);
        var i = 2;
        while (!used.add('$stem ($i)$ext'.toLowerCase())) {
          i++;
        }
        name = '$stem ($i)$ext';
      }
      await encoder.addFile(file, name);
      exported++;
    }
  } finally {
    await encoder.close();
  }
  return BatchExportResult(
      file: File(outputPath), exported: exported, missingTitles: missing);
}

/// Soft-delete [books] and remove their local files/covers.
/// Returns how many were marked deleted; file removal is best-effort.
Future<int> deleteBooksBatch(List<Book> books) async {
  var deleted = 0;
  for (final book in books) {
    await bookDao.updateBook(book.copyWith(isDeleted: true));
    deleted++;
    for (final path in [book.fileFullPath, book.coverFullPath]) {
      try {
        final file = File(path);
        if (await file.exists()) await file.delete();
      } catch (_) {}
    }
  }
  return deleted;
}
