// V2: free-space checks before download/import so a full disk fails
// with a clear message instead of a half-written file.
import 'package:flutter/services.dart';

class StorageSpace {
  static const _channel = MethodChannel('com.wanx.reader.v2/install_info');

  /// Bytes available on the app data volume, or null when unknown
  /// (non-Android / channel unavailable) — unknown never blocks.
  static Future<int?> freeBytes() async {
    try {
      final v = await _channel.invokeMethod<int>('getFreeSpace');
      return v;
    } catch (_) {
      return null;
    }
  }

  /// Returns a user-facing warning when free space is below
  /// [neededBytes] (plus a safety margin), else null.
  static Future<String?> warningIfLow(int neededBytes) async {
    final free = await freeBytes();
    if (free == null) return null;
    final required = neededBytes + 50 * 1024 * 1024; // 50MB margin
    if (free >= required) return null;
    return '存储空间不足：可用 ${_fmt(free)}，预计需要 ${_fmt(required)}，'
        '请清理空间后重试';
  }

  static String _fmt(int bytes) {
    if (bytes >= 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
    }
    return '${(bytes / (1024 * 1024)).toStringAsFixed(0)} MB';
  }
}
