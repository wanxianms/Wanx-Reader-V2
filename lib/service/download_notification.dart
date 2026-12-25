// [book-source] V2 Android foreground-service download notification.
// Dart owns download state; the native service only displays it and
// forwards pause/resume/cancel actions back here. All calls are
// best-effort: on non-Android or when the service cannot start, the
// download itself is unaffected.
import 'dart:io';

import 'package:flutter/services.dart';

typedef DownloadNotificationAction = void Function(String action, String key);

class DownloadNotification {
  DownloadNotification._();

  static const _channel =
      MethodChannel('com.wanx.reader.v2/download_service');

  static DownloadNotificationAction? _onAction;
  static bool _handlerInstalled = false;

  static void setActionHandler(DownloadNotificationAction handler) {
    _onAction = handler;
    if (_handlerInstalled) return;
    _handlerInstalled = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method != 'downloadAction') return null;
      final args = call.arguments;
      if (args is Map) {
        final action = args['action'];
        final key = args['key'];
        if (action is String && key is String) _onAction?.call(action, key);
      }
      return null;
    });
  }

  static Future<void> requestPermission() async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>('requestNotificationPermission');
    } catch (_) {}
  }

  /// [state] is 'running' (pause/cancel actions) or 'paused'
  /// (resume/cancel actions).
  static Future<void> show({
    required String key,
    required String title,
    required String text,
    required int done,
    required int total,
    required String state,
  }) async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>('showDownload', {
        'key': key,
        'title': title,
        'text': text,
        'done': done,
        'total': total,
        'state': state,
      });
    } catch (_) {}
  }

  /// One-shot completion/failure notification (swipeable, not the
  /// resident progress notification).
  static Future<void> showComplete({
    required String key,
    required String title,
    required String text,
  }) async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>('showDownloadComplete', {
        'key': key,
        'title': title,
        'text': text,
      });
    } catch (_) {}
  }

  /// WorkManager backstop: while unfinished downloads exist, Android
  /// periodically checks and prompts to reopen the app so startup
  /// recovery can resume them. Cleared when nothing is unfinished.
  static Future<void> scheduleRecovery({
    required bool unfinished,
    String? title,
    int count = 0,
  }) async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>('scheduleDownloadRecovery', {
        'unfinished': unfinished,
        'title': title,
        'count': count,
      });
    } catch (_) {}
  }

  static Future<void> remove(String key) async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>('removeDownload', {'key': key});
    } catch (_) {}
  }

  /// Notification body for a task; pure so it can be unit-tested.
  static String progressText({
    required int done,
    required int total,
    required int failed,
    required String statusLabel,
  }) {
    final percent = total == 0 ? 0 : (done * 100 ~/ total);
    final failPart = failed > 0 ? ' · $failed 章失败' : '';
    return '$statusLabel $done/$total 章（$percent%）$failPart';
  }

  /// Completion notification body; pure so it can be unit-tested.
  static String completeText({
    required int total,
    required int failed,
    String? error,
  }) {
    if (error != null && error.isNotEmpty) return '下载失败：$error';
    if (failed > 0) return '已加入书架，$total 章中 $failed 章下载失败，可在下载中心重试';
    return '已下载全部 $total 章并加入书架';
  }
}
