// [book-source] V2 import format detection: extension + magic bytes,
// so unsupported or misnamed files get a clear explanation instead of
// a silent failure. Pure logic, unit-tested.
import 'dart:io';
import 'dart:typed_data';

enum ImportBookFormat { epub, mobi, azw3, fb2, txt, pdf, unknown }

class ImportFormatResult {
  const ImportFormatResult({
    required this.format,
    required this.extension,
    required this.supported,
    this.warning,
  });

  final ImportBookFormat format;
  final String extension;
  final bool supported;

  /// Non-null when the content does not match the extension, or the
  /// format is unsupported (explains why / what to do).
  final String? warning;

  String get label => switch (format) {
        ImportBookFormat.epub => 'EPUB',
        ImportBookFormat.mobi => 'MOBI',
        ImportBookFormat.azw3 => 'AZW3',
        ImportBookFormat.fb2 => 'FB2',
        ImportBookFormat.txt => 'TXT',
        ImportBookFormat.pdf => 'PDF',
        ImportBookFormat.unknown => '未知格式',
      };
}

const supportedImportExtensions = ['epub', 'mobi', 'azw3', 'fb2', 'txt', 'pdf'];

ImportBookFormat _fromExtension(String ext) => switch (ext) {
      'epub' => ImportBookFormat.epub,
      'mobi' => ImportBookFormat.mobi,
      'azw3' => ImportBookFormat.azw3,
      'fb2' => ImportBookFormat.fb2,
      'txt' => ImportBookFormat.txt,
      'pdf' => ImportBookFormat.pdf,
      _ => ImportBookFormat.unknown,
    };

/// Detect from the first bytes of the file. [head] should be up to
/// the first 128 bytes (may be shorter / empty).
ImportBookFormat detectFormatFromHead(Uint8List head) {
  if (head.length >= 4 &&
      head[0] == 0x25 && // %PDF
      head[1] == 0x50 &&
      head[2] == 0x44 &&
      head[3] == 0x46) {
    return ImportBookFormat.pdf;
  }
  if (head.length >= 4 &&
      head[0] == 0x50 && // PK.. (zip container: EPUB)
      head[1] == 0x4B &&
      head[2] == 0x03 &&
      head[3] == 0x04) {
    return ImportBookFormat.epub;
  }
  // MOBI/AZW3: "BOOKMOBI" at offset 60.
  if (head.length >= 68 &&
      String.fromCharCodes(head.sublist(60, 68)) == 'BOOKMOBI') {
    return ImportBookFormat.mobi;
  }
  final text = String.fromCharCodes(
      head.where((b) => b == 0x09 || b == 0x0A || b == 0x0D || b >= 0x20));
  final trimmed = text.trimLeft().toLowerCase();
  if (trimmed.startsWith('<?xml') && trimmed.contains('fictionbook')) {
    return ImportBookFormat.fb2;
  }
  return ImportBookFormat.unknown;
}

/// Combine extension and content detection into a user-facing result.
ImportFormatResult classifyImport(String fileName, Uint8List head) {
  final dot = fileName.lastIndexOf('.');
  final ext = dot < 0 ? '' : fileName.substring(dot + 1).toLowerCase();
  final byExt = _fromExtension(ext);
  final byHead = detectFormatFromHead(head);

  if (byExt == ImportBookFormat.unknown) {
    return ImportFormatResult(
      format: byHead,
      extension: ext,
      supported: false,
      warning: ext.isEmpty
          ? '没有文件扩展名，无法识别格式；支持 '
              '${supportedImportExtensions.join(' / ')}'
          : '不支持 .$ext 格式；支持 '
              '${supportedImportExtensions.join(' / ')}',
    );
  }
  // MOBI and AZW3 share the BOOKMOBI magic; treat them as matching.
  final mobiFamily = (byExt == ImportBookFormat.mobi ||
          byExt == ImportBookFormat.azw3) &&
      byHead == ImportBookFormat.mobi;
  String? warning;
  if (byHead != ImportBookFormat.unknown && byHead != byExt && !mobiFamily) {
    warning = '文件内容看起来是 ${_labelOf(byHead)}，'
        '与扩展名 .$ext 不一致，可能无法正常导入';
  } else if (byExt == ImportBookFormat.epub &&
      byHead == ImportBookFormat.unknown &&
      head.isNotEmpty) {
    warning = '文件内容不是有效的 EPUB（ZIP）结构，可能已损坏';
  }
  return ImportFormatResult(
    format: byExt,
    extension: ext,
    supported: true,
    warning: warning,
  );
}

String _labelOf(ImportBookFormat f) =>
    ImportFormatResult(format: f, extension: '', supported: true).label;

/// Read the head bytes and classify a real file. Never throws.
ImportFormatResult classifyImportFile(File file) {
  Uint8List head = Uint8List(0);
  try {
    final raf = file.openSync();
    try {
      head = raf.readSync(128);
    } finally {
      raf.closeSync();
    }
  } catch (_) {}
  final name = file.path.split(Platform.pathSeparator).last;
  return classifyImport(name, head);
}
