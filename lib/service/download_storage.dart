// V2 download-directory / temp-space management.
//
// Read-only scan of the well-known download locations plus two
// explicit cleanups the UI confirms first:
//   * stale temp files (.partial/.tmp) not referenced by a task
//     and not inside an active task's cache directory
//   * chapter cache of fully completed tasks (re-downloading such
//     a book would refetch chapters; the bookshelf copy is safe)
// Referenced files and active tasks are never touched.
import 'dart:io';

import 'package:path/path.dart' as p;

class DownloadStorageInfo {
  const DownloadStorageInfo({
    required this.downloadsBytes,
    required this.tempBytes,
    required this.tempCount,
    required this.completedCacheBytes,
    required this.completedCacheCount,
    this.overlapBytes = 0,
  });

  /// Total size of documents/downloads (chapter caches).
  final int downloadsBytes;

  /// Size/count of unreferenced .partial/.tmp temp files.
  final int tempBytes;
  final int tempCount;

  /// Size/count of completed tasks' chapter-cache directories.
  final int completedCacheBytes;
  final int completedCacheCount;

  /// Temp bytes that live inside completed-cache directories and
  /// are therefore counted in both totals above.
  final int overlapBytes;

  int get reclaimableBytes =>
      tempBytes + completedCacheBytes - overlapBytes;
}

String formatStorageBytes(int bytes) {
  if (bytes <= 0) return '0 B';
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
  }
  return '${(bytes / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
}

bool isTempFileName(String name) {
  final lower = name.toLowerCase();
  return lower.endsWith('.partial') ||
      lower.endsWith('.tmp') ||
      lower.endsWith('.epub.tmp');
}

class DownloadStorageManager {
  DownloadStorageManager({
    required this.documentsPath,
    required Set<String> referencedPaths,
    required this.activeTaskIds,
    required this.completedTaskIds,
  }) : referencedPaths = referencedPaths
            .map((path) => p.normalize(p.absolute(path)))
            .toSet();

  final String documentsPath;

  /// Absolute paths still referenced (task temp EPUBs, library).
  final Set<String> referencedPaths;

  /// Tasks currently running: their cache/temp files are untouchable.
  final Set<String> activeTaskIds;

  /// Fully completed tasks whose chapter cache may be reclaimed.
  final Set<String> completedTaskIds;

  String _norm(String path) => p.normalize(p.absolute(path));
  bool _referenced(String path) => referencedPaths.contains(_norm(path));

  Directory get _downloadsDir =>
      Directory(p.join(documentsPath, 'downloads'));

  int _sizeOf(FileSystemEntity e) {
    try {
      if (e is File) return e.lengthSync();
      if (e is Directory) {
        var total = 0;
        for (final child in e.listSync(recursive: true)) {
          if (child is File) total += child.lengthSync();
        }
        return total;
      }
    } catch (_) {}
    return 0;
  }

  /// Temp files eligible for cleanup: .partial/.tmp in the
  /// documents root and inside non-active download task dirs,
  /// excluding anything referenced.
  Future<List<File>> _tempFiles() async {
    final result = <File>[];
    final root = Directory(documentsPath);
    if (await root.exists()) {
      await for (final e in root.list()) {
        if (e is! File ||
            !isTempFileName(p.basename(e.path)) ||
            _referenced(e.path)) {
          continue;
        }
        // An active task's temp EPUB is written as
        // '<name>-<taskId8>.epub.partial' in this root and is not
        // referenced yet; deleting it mid-write fails the download.
        final name = p.basename(e.path);
        final inFlight = activeTaskIds.any((id) =>
            id.length >= 8 && name.contains('-${id.substring(0, 8)}.'));
        if (!inFlight) result.add(e);
      }
    }
    if (await _downloadsDir.exists()) {
      await for (final e in _downloadsDir.list()) {
        if (e is! Directory) continue;
        if (activeTaskIds.contains(p.basename(e.path))) continue;
        await for (final child in e.list(recursive: true)) {
          if (child is File &&
              isTempFileName(p.basename(child.path)) &&
              !_referenced(child.path)) {
            result.add(child);
          }
        }
      }
    }
    return result;
  }

  List<Directory> _completedCacheDirs() {
    final downloadsRoot = p.normalize(p.absolute(_downloadsDir.path));
    return [
      for (final id in completedTaskIds)
        if (!activeTaskIds.contains(id) &&
            p.isWithin(
                downloadsRoot,
                p.normalize(
                    p.absolute(p.join(_downloadsDir.path, id)))))
          Directory(p.join(_downloadsDir.path, id)),
    ];
  }

  Future<DownloadStorageInfo> scan() async {
    var downloadsBytes = 0;
    if (await _downloadsDir.exists()) {
      downloadsBytes = _sizeOf(_downloadsDir);
    }
    final temps = await _tempFiles();
    var tempBytes = 0;
    for (final f in temps) {
      tempBytes += _sizeOf(f);
    }
    var completedBytes = 0;
    var completedCount = 0;
    final completedDirs = <String>[];
    for (final dir in _completedCacheDirs()) {
      if (await dir.exists()) {
        completedBytes += _sizeOf(dir);
        completedCount++;
        completedDirs.add(p.normalize(p.absolute(dir.path)));
      }
    }
    // Temp files inside completed-cache dirs are in both totals.
    var overlapBytes = 0;
    for (final f in temps) {
      final path = p.normalize(p.absolute(f.path));
      if (completedDirs.any((dir) => p.isWithin(dir, path))) {
        overlapBytes += _sizeOf(f);
      }
    }
    return DownloadStorageInfo(
      downloadsBytes: downloadsBytes,
      tempBytes: tempBytes,
      tempCount: temps.length,
      completedCacheBytes: completedBytes,
      completedCacheCount: completedCount,
      overlapBytes: overlapBytes,
    );
  }

  /// Delete eligible temp files. Returns (files removed, bytes).
  Future<(int, int)> cleanupTempFiles() async {
    var removed = 0;
    var bytes = 0;
    for (final file in await _tempFiles()) {
      final size = _sizeOf(file);
      try {
        await file.delete();
        removed++;
        bytes += size;
      } catch (_) {}
    }
    return (removed, bytes);
  }

  /// Delete completed tasks' chapter caches. Returns (dirs, bytes).
  Future<(int, int)> cleanupCompletedCache() async {
    var removed = 0;
    var bytes = 0;
    for (final dir in _completedCacheDirs()) {
      if (!await dir.exists()) continue;
      final size = _sizeOf(dir);
      try {
        await dir.delete(recursive: true);
        removed++;
        bytes += size;
      } catch (_) {}
    }
    return (removed, bytes);
  }
}
