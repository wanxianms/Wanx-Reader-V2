import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/utils/book_metadata/epub_metadata.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:path/path.dart' as path;

/// Save a base64 data-URI cover image under the local cover
/// directory and return its database-relative path
/// (`cover/<name>.<ext>`).
///
/// Returns '' when there is no usable image. The old version
/// returned the bare [name] (no extension, no file written) on
/// any failure — empty cover, missing MIME type in the data URI,
/// missing cover directory — so the book row pointed at a cover
/// file that never existed and the bookshelf showed a placeholder
/// even though the EPUB itself carried a cover.
Future<String> saveImageToLocal(String? imageFile, String name) async {
  if (imageFile == null || imageFile.trim().isEmpty) {
    return '';
  }
  try {
    // image is base64 encoded
    // data:image/jpeg;base64,/9j/4AAQSkZJRgABAQAAAQABAAD//gA8Q1JFQVRPUjogZ2...
    // The MIME part may be absent (data:;base64,...) when the
    // reader blob had no type; sniff the bytes instead of
    // trusting the header.
    final comma = imageFile.indexOf(',');
    if (comma < 0) return '';
    final header = imageFile.substring(0, comma);
    final bytes = base64.decode(imageFile.substring(comma + 1).trim());
    if (bytes.isEmpty) return '';
    final extension = _coverExtension(header, bytes);
    if (extension == null) return '';

    final dbPath = '$name.$extension';
    final file = File(getBasePath(dbPath));
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes, flush: true);
    if (!await file.exists() || await file.length() == 0) return '';
    return dbPath;
  } catch (e) {
    AnxLog.severe('Error saving cover image\n$e');
    return '';
  }
}

String? _coverExtension(String dataUriHeader, Uint8List bytes) {
  final match =
      RegExp(r'data:image/([a-zA-Z0-9.+-]+)').firstMatch(dataUriHeader);
  var ext = match?.group(1)?.toLowerCase();
  if (ext == 'jpeg') ext = 'jpg';
  if (ext != null &&
      const {'jpg', 'png', 'gif', 'webp', 'bmp'}.contains(ext)) {
    return ext;
  }
  // Sniff magic bytes when the header is missing/unknown.
  if (bytes.length >= 12) {
    if (bytes[0] == 0xFF && bytes[1] == 0xD8) return 'jpg';
    if (bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47) {
      return 'png';
    }
    if (bytes[0] == 0x47 && bytes[1] == 0x49 && bytes[2] == 0x46) {
      return 'gif';
    }
    if (bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x45 &&
        bytes[10] == 0x42 &&
        bytes[11] == 0x50) {
      return 'webp';
    }
    if (bytes[0] == 0x42 && bytes[1] == 0x4D) return 'bmp';
  }
  return null;
}

/// Extract the cover embedded in [book]'s local EPUB file, save it
/// to the local cover directory, and point the book row at it.
/// Returns true when a cover was saved. Used to heal books that
/// were imported before the cover reached local storage (the
/// reader-JS metadata path can return no cover even when the
/// EPUB embeds one).
Future<bool> extractLocalCover(Book book) async {
  try {
    final file = File(book.fileFullPath);
    if (!await file.exists()) return false;
    if (path.extension(file.path).toLowerCase() != '.epub') return false;
    final metadata = await readEpubMetadata(file);
    if (metadata.cover.isEmpty) return false;
    final base = path.basenameWithoutExtension(book.filePath);
    final dbCoverPath =
        await saveImageToLocal(metadata.cover, 'cover/$base');
    if (dbCoverPath.isEmpty) return false;
    book.coverPath = dbCoverPath;
    await bookDao.updateCoverPath(book.id, dbCoverPath);
    return true;
  } catch (e) {
    AnxLog.warning('extractLocalCover failed for ${book.title}: $e');
    return false;
  }
}

final Set<int> _coverHealAttempted = <int>{};
bool _coverHealRunning = false;

/// Heal every book whose local cover file is missing by pulling
/// the cover out of its EPUB. Each book is attempted once per app
/// run so a coverless EPUB is not re-parsed on every refresh.
/// Returns how many covers were restored.
Future<int> healMissingCovers(List<Book> books) async {
  if (_coverHealRunning) return 0;
  final missing = books
      .where((book) =>
          !book.isDeleted &&
          !_coverHealAttempted.contains(book.id) &&
          (book.coverPath.trim().isEmpty ||
              !File(book.coverFullPath).existsSync()))
      .toList();
  if (missing.isEmpty) return 0;
  _coverHealRunning = true;
  var healed = 0;
  try {
    for (final book in missing) {
      _coverHealAttempted.add(book.id);
      if (await extractLocalCover(book)) healed++;
    }
  } finally {
    _coverHealRunning = false;
  }
  return healed;
}
