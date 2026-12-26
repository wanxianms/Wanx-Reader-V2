// V2 orphan-file scan/cleanup (plan stage 4).
// Only well-known app directories are considered, referenced files
// are never touched, and recent files are skipped so an import or
// download still in flight cannot be deleted. Scan is read-only;
// deletion happens only through [OrphanFileScanner.cleanup] with an
// explicit report (the UI asks the user first).
import 'dart:io';

import 'package:path/path.dart' as p;

class OrphanFile {
  const OrphanFile({
    required this.path,
    required this.bytes,
    required this.reason,
    required this.isDirectory,
  });
  final String path;
  final int bytes;
  final String reason;
  final bool isDirectory;
}

class OrphanScanReport {
  const OrphanScanReport(this.orphans);
  final List<OrphanFile> orphans;
  int get count => orphans.length;
  int get totalBytes => orphans.fold(0, (sum, o) => sum + o.bytes);
  bool get isEmpty => orphans.isEmpty;
}

class OrphanFileScanner {
  OrphanFileScanner({
    required this.documentsPath,
    required Set<String> referencedPaths,
    required this.knownDownloadTaskIds,
    this.minAge = const Duration(hours: 24),
    DateTime? now,
  })  : referencedPaths = referencedPaths.map(_normalize).toSet(),
        _now = now ?? DateTime.now();

  static String _normalize(String path) => p.normalize(p.absolute(path));

  /// App documents root containing file/, cover/, downloads/.
  final String documentsPath;

  /// Absolute paths still referenced by the library / source records.
  final Set<String> referencedPaths;

  /// Task ids present in download_tasks; other downloads/<id> dirs
  /// are leftovers of deleted tasks.
  final Set<String> knownDownloadTaskIds;
  final Duration minAge;
  final DateTime _now;

  String _norm(String path) => _normalize(path);

  bool _referenced(String path) => referencedPaths.contains(_norm(path));

  bool _oldEnough(FileSystemEntity e) {
    try {
      var newest = e.statSync().modified;
      if (e is Directory) {
        // Writing an existing file inside does not bump the
        // directory mtime; judge age by the newest entry so a
        // cache still being written is never considered stale.
        for (final child in e.listSync(recursive: true)) {
          final modified = child.statSync().modified;
          if (modified.isAfter(newest)) newest = modified;
        }
      }
      return _now.difference(newest) >= minAge;
    } catch (_) {
      return false;
    }
  }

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

  Future<OrphanScanReport> scan() async {
    final orphans = <OrphanFile>[];

    // 1) downloads/<taskId> for tasks no longer in the database.
    final downloadsDir = Directory(p.join(documentsPath, 'downloads'));
    if (await downloadsDir.exists()) {
      await for (final e in downloadsDir.list()) {
        if (e is! Directory) continue;
        final id = p.basename(e.path);
        if (knownDownloadTaskIds.contains(id)) continue;
        if (!_oldEnough(e)) continue;
        orphans.add(OrphanFile(
          path: e.path,
          bytes: _sizeOf(e),
          reason: '已删除下载任务的章节缓存',
          isDirectory: true,
        ));
      }
    }

    // 2) Book/cover files not referenced by any library record.
    for (final sub in const ['file', 'cover']) {
      final dir = Directory(p.join(documentsPath, sub));
      if (!await dir.exists()) continue;
      await for (final e in dir.list(recursive: true)) {
        if (e is! File) continue;
        if (_referenced(e.path)) continue;
        if (!_oldEnough(e)) continue;
        orphans.add(OrphanFile(
          path: e.path,
          bytes: _sizeOf(e),
          reason: sub == 'file' ? '书库未引用的书籍文件' : '书库未引用的封面文件',
          isDirectory: false,
        ));
      }
    }

    // 3) Stale partial/temp EPUBs in the documents root.
    final root = Directory(documentsPath);
    if (await root.exists()) {
      await for (final e in root.list()) {
        if (e is! File) continue;
        final name = p.basename(e.path).toLowerCase();
        final stale = name.endsWith('.partial.epub') ||
            name.endsWith('.epub.partial') ||
            name.endsWith('.partial') ||
            name.endsWith('.epub.tmp') ||
            name.endsWith('.tmp');
        if (!stale || _referenced(e.path) || !_oldEnough(e)) continue;
        orphans.add(OrphanFile(
          path: e.path,
          bytes: _sizeOf(e),
          reason: '残留的临时文件',
          isDirectory: false,
        ));
      }
    }

    orphans.sort((a, b) => b.bytes.compareTo(a.bytes));
    return OrphanScanReport(orphans);
  }

  /// Delete exactly the files in [report], re-checking references
  /// first. Returns how many entries were removed.
  Future<int> cleanup(OrphanScanReport report) async {
    var removed = 0;
    final root = _norm(documentsPath);
    for (final orphan in report.orphans) {
      if (_referenced(orphan.path)) continue;
      // Defense in depth: never delete outside the documents root,
      // whatever a stale/hand-built report contains.
      final target = _norm(orphan.path);
      if (target == root || !p.isWithin(root, target)) continue;
      try {
        if (orphan.isDirectory) {
          final dir = Directory(orphan.path);
          if (await dir.exists()) {
            await dir.delete(recursive: true);
            removed++;
          }
        } else {
          final file = File(orphan.path);
          if (await file.exists()) {
            await file.delete();
            removed++;
          }
        }
      } catch (_) {
        // Keep going; one locked file must not block the rest.
      }
    }
    return removed;
  }
}
