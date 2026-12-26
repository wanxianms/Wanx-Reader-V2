// V2 unified local import pipeline.
//
// Every path that puts a local file on the bookshelf — file picker,
// drag & drop, share intent, and the whole-book download import —
// goes through [LocalImportService.importFile] so they all get the
// same guarantees:
//   * streaming MD5 + SHA-256 fingerprint (one pass, constant memory)
//   * case-insensitive extension handling (BOOK.TXT / BOOK.EPUB …)
//   * TXT -> EPUB conversion for .txt in any case
//   * lenient EPUB structural validation before import
//   * streaming copy + atomic rename when a normalized staging copy
//     is needed, and in saveBook's publish step
//   * the imported bookshelf id is returned to the caller
//   * the source file is deleted only after a successful import
//     (and only when the caller asks); failures keep it for retry
//
// Metadata extraction itself (headless WebView in service/book.dart)
// is injected as [LocalImportMetadataImporter] to avoid an import
// cycle; it receives the prepared file and the source MD5 and must
// return the bookshelf book id.
import 'dart:async';
import 'dart:io';

import 'package:anx_reader/book_source/epub/epub_validator.dart';
import 'package:anx_reader/service/convert_to_epub/txt/convert_from_txt.dart';
import 'package:anx_reader/service/import_format.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

/// Imports [file] into the bookshelf (metadata + library copy) and
/// returns the book id. [md5] is the fingerprint of the original
/// source file (for TXT that is the .txt, matching historical
/// duplicate detection).
typedef LocalImportMetadataImporter = Future<int> Function(
    File file, String md5);

class LocalImportResult {
  const LocalImportResult({
    required this.bookId,
    required this.md5,
    required this.sha256,
    required this.format,
  });

  final int bookId;
  final String md5;
  final String sha256;
  final ImportBookFormat format;
}

class FileFingerprints {
  const FileFingerprints({required this.md5, required this.sha256});
  final String md5;
  final String sha256;
}

class LocalImportService {
  LocalImportService._();

  /// Lowercase extension without the dot ('' when none).
  /// Manual basename scan (not p.extension) so a file literally
  /// named '.epub' classifies the same way classifyImportFile
  /// sees it, instead of staging to a trailing-dot name.
  static String extensionOf(String path) {
    final base = p.basename(path);
    final dot = base.lastIndexOf('.');
    if (dot < 0 || dot == base.length - 1) return '';
    return base.substring(dot + 1).toLowerCase();
  }

  static bool isTxtPath(String path) => extensionOf(path) == 'txt';
  static bool isEpubPath(String path) => extensionOf(path) == 'epub';

  /// Streaming MD5 + SHA-256 in a single pass over the file.
  static Future<FileFingerprints> fingerprint(File file) async {
    final md5Sink = _DigestSink();
    final shaSink = _DigestSink();
    final md5Input = md5.startChunkedConversion(md5Sink);
    final shaInput = sha256.startChunkedConversion(shaSink);
    await for (final chunk in file.openRead()) {
      md5Input.add(chunk);
      shaInput.add(chunk);
    }
    md5Input.close();
    shaInput.close();
    return FileFingerprints(
      md5: md5Sink.digest.toString(),
      sha256: shaSink.digest.toString(),
    );
  }

  /// Streaming copy to [target] via a `.partial` sibling + atomic
  /// rename in the same directory, so a killed process never leaves
  /// a truncated file at the final path. Returns the fingerprints
  /// of the copied bytes (computed while streaming).
  static Future<FileFingerprints> streamCopyAtomic(
      File source, File target) async {
    await target.parent.create(recursive: true);
    // Unique partial name: concurrent copies to the same target
    // must not share (and delete) each other's partial file. The
    // .partial suffix is kept so temp cleanup still recognizes it.
    final partial = File(
        '${target.path}.${pid}-${DateTime.now().microsecondsSinceEpoch}.partial');
    final md5Sink = _DigestSink();
    final shaSink = _DigestSink();
    final md5Input = md5.startChunkedConversion(md5Sink);
    final shaInput = sha256.startChunkedConversion(shaSink);
    IOSink? sink;
    try {
      sink = partial.openWrite();
      await for (final chunk in source.openRead()) {
        md5Input.add(chunk);
        shaInput.add(chunk);
        sink.add(chunk);
      }
      await sink.flush();
      await sink.close();
      sink = null;
      md5Input.close();
      shaInput.close();
      try {
        // POSIX rename replaces atomically; only fall back to
        // delete-then-rename where the platform refuses to
        // overwrite, so a failed publish cannot first destroy an
        // existing valid file.
        await partial.rename(target.path);
      } on FileSystemException {
        if (await target.exists()) await target.delete();
        await partial.rename(target.path);
      }
    } catch (_) {
      try {
        await sink?.close();
      } catch (_) {}
      try {
        if (await partial.exists()) await partial.delete();
      } catch (_) {}
      rethrow;
    }
    return FileFingerprints(
      md5: md5Sink.digest.toString(),
      sha256: shaSink.digest.toString(),
    );
  }

  /// Import [source] and return the bookshelf id + fingerprints.
  ///
  /// [deleteSourceOnSuccess]: picker/share temp copies are deleted
  /// after a successful import; the download import keeps ownership
  /// of its temp EPUB (it deletes it itself once the task settles).
  /// On failure the source is always kept so the import can retry.
  static Future<LocalImportResult> importFile(
    File source, {
    required LocalImportMetadataImporter importMetadata,
    bool deleteSourceOnSuccess = false,
  }) async {
    if (!await source.exists()) {
      throw StateError('导入失败：文件不存在');
    }
    if (await source.length() == 0) {
      throw StateError('导入失败：文件为空');
    }
    final format = classifyImportFile(source);
    if (!format.supported) {
      throw StateError('导入失败：${format.warning ?? '不支持的文件格式'}');
    }

    // Fingerprint the original source (streaming). For TXT this is
    // the .txt hash, preserving existing duplicate detection.
    final FileFingerprints prints;
    try {
      prints = await fingerprint(source);
    } catch (e) {
      throw StateError('导入失败：无法读取文件（$e）');
    }

    File working = source;
    File? stagedTemp;
    try {
      if (isTxtPath(source.path)) {
        // Any case: .txt / .TXT / .Txt all convert to EPUB first.
        working = await convertFromTxt(source);
        stagedTemp = working;
      } else if (p.extension(source.path) !=
          '.${extensionOf(source.path)}') {
        // Uppercase/mixed extension (BOOK.EPUB): stage a normalized
        // lowercase copy via streaming copy + atomic rename so the
        // reader and library paths see a canonical extension.
        final stagedName = '.wanx-import-${prints.sha256.substring(0, 16)}'
            '-${DateTime.now().microsecondsSinceEpoch}'
            '.${extensionOf(source.path)}';
        var staged = File(p.join(source.parent.path, stagedName));
        FileFingerprints copied;
        try {
          copied = await streamCopyAtomic(source, staged);
        } on FileSystemException {
          // Source directory may be read-only (share cache): stage
          // in the system temp directory instead of failing an
          // import that used to work.
          staged = File(p.join(Directory.systemTemp.path, stagedName));
          copied = await streamCopyAtomic(source, staged);
        }
        if (copied.sha256 != prints.sha256) {
          await _deleteQuietly(staged);
          throw StateError('导入失败：复制文件时校验不一致，请重试');
        }
        working = staged;
        stagedTemp = staged;
      }

      if (isEpubPath(working.path)) {
        final validation =
            EpubValidator.validateImportableFile(working.path);
        if (!validation.ok) {
          throw StateError('EPUB 校验失败：${validation.message}');
        }
      }

      final bookId = await importMetadata(working, prints.md5);
      // Committed. The metadata importer (saveBook) normally deletes
      // the working file it published from; delete-quietly is a
      // no-op then, and honors the ownership contract when an
      // importer leaves its input behind.
      if (stagedTemp != null) await _deleteQuietly(stagedTemp);
      if (deleteSourceOnSuccess) await _deleteQuietly(source);
      return LocalImportResult(
        bookId: bookId,
        md5: prints.md5,
        sha256: prints.sha256,
        format: format.format,
      );
    } catch (e) {
      // Failure keeps the source untouched for retry; only our own
      // staging/conversion temp is removed.
      if (stagedTemp != null &&
          p.absolute(stagedTemp.path) != p.absolute(source.path)) {
        await _deleteQuietly(stagedTemp);
      }
      AnxLog.severe('LocalImportService import failed: $e');
      rethrow;
    }
  }

  static Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }
}

class _DigestSink implements Sink<Digest> {
  Digest? _digest;
  Digest get digest => _digest!;
  @override
  void add(Digest data) => _digest = data;
  @override
  void close() {}
}
