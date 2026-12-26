// [book-source] V2 Android foreground-service download notification.
// Dart owns download state; the native service only displays it and
// forwards pause/resume/cancel actions back here. All calls are
// best-effort: on non-Android or when the service cannot start, the
// download itself is unaffected.
import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

typedef DownloadNotificationAction = FutureOr<void> Function(
    String action, String key);

/// One notification action (pause/resume/cancel) persisted by the
/// native service in SharedPreferences before forwarding, so a tap
/// that arrives while the Flutter process is dead is not lost: it
/// is consumed (and cleared) on next launch. See
/// DownloadForegroundService / MainActivity.
class PendingDownloadAction {
  const PendingDownloadAction({
    required this.id,
    required this.action,
    required this.key,
    required this.atMillis,
  });

  final String id;
  final String action;
  final String key;
  final int atMillis;

  /// Actions older than this are dropped instead of replayed: a
  /// stale cancel must not kill a fresh re-download of the same
  /// book started days later.
  static const maxAge = Duration(hours: 24);

  bool isExpired(DateTime now) {
    final age = now.millisecondsSinceEpoch - atMillis;
    // A far-future timestamp (clock skew / corrupt row) must not
    // make an action immortal either.
    return age > maxAge.inMilliseconds || age < -maxAge.inMilliseconds;
  }

  static PendingDownloadAction? fromMap(Object? value) {
    if (value is! Map) return null;
    final id = value['id'];
    final action = value['action'];
    final key = value['key'];
    final at = value['at'];
    if (id is! String || action is! String || key is! String) return null;
    if (action != 'pause' && action != 'resume' && action != 'cancel') {
      return null;
    }
    return PendingDownloadAction(
      id: id,
      action: action,
      key: key,
      atMillis: at is num ? at.toInt() : 0,
    );
  }
}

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
        final id = args['id'];
        if (action is String && key is String) {
          await _onAction?.call(action, key);
          // Delivered live: drop the persisted copy so it is not
          // replayed on next launch. If the process dies before
          // this clear lands, replay is idempotent (pause/cancel
          // on a settled task, resume re-attaches to the run).
          if (id is String) await _clearPending([id]);
        }
      }
      return null;
    });
  }

  static Future<void> _clearPending(List<String> ids) async {
    if (!Platform.isAndroid || ids.isEmpty) return;
    try {
      await _channel
          .invokeMethod<void>('clearPendingDownloadActions', {'ids': ids});
    } catch (_) {}
  }

  /// Consume actions persisted while the process was dead: fetch,
  /// dispatch each to [handler] in tap order, then clear exactly
  /// the ones that were dispatched (expired ones are cleared
  /// without dispatch). Returns how many were dispatched.
  static Future<int> consumePendingActions(
      DownloadNotificationAction handler) async {
    if (!Platform.isAndroid) return 0;
    List<dynamic>? raw;
    try {
      raw = await _channel
          .invokeMethod<List<dynamic>>('getPendingDownloadActions');
    } catch (_) {
      return 0;
    }
    if (raw == null || raw.isEmpty) return 0;
    final now = DateTime.now();
    final clearIds = <String>[];
    final pendingActions = <PendingDownloadAction>[];
    for (final entry in raw) {
      final pending = PendingDownloadAction.fromMap(entry);
      if (pending == null) {
        // Clear unparseable entries too, or they are re-fetched on
        // every launch forever.
        if (entry is Map && entry['id'] is String) {
          clearIds.add(entry['id'] as String);
        }
        continue;
      }
      clearIds.add(pending.id);
      pendingActions.add(pending);
    }
    // Dispatch in tap order regardless of storage order.
    pendingActions.sort((a, b) => a.atMillis.compareTo(b.atMillis));
    var dispatched = 0;
    for (final pending in pendingActions) {
      if (pending.isExpired(now)) continue;
      try {
        await handler(pending.action, pending.key);
        dispatched++;
      } catch (_) {
        // Keep the id in clearIds: a handler failure here would
        // fail identically on every launch; the download center
        // remains the manual fallback.
      }
    }
    await _clearPending(clearIds);
    return dispatched;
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
        'done': total > 0 ? done.clamp(0, total) : 0,
        'total': total < 0 ? 0 : total,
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
    final safeTotal = total < 0 ? 0 : total;
    final safeDone = safeTotal == 0 ? 0 : done.clamp(0, safeTotal);
    final percent = safeTotal == 0 ? 0 : (safeDone * 100 ~/ safeTotal);
    final failPart = failed > 0 ? ' · $failed 章失败' : '';
    return '$statusLabel $safeDone/$safeTotal 章（$percent%）$failPart';
  }

  /// Completion notification body; pure so it can be unit-tested.
  static String completeText({
    required int total,
    required int failed,
    String? error,
    int imageFailed = 0,
  }) {
    if (error != null && error.isNotEmpty) return '下载失败：$error';
    final imagePart = imageFailed > 0 ? '，$imageFailed 张图片下载失败' : '';
    if (failed > 0) {
      return '已加入书架，$total 章中 $failed 章下载失败$imagePart，可在下载中心重试';
    }
    return '已下载全部 $total 章并加入书架$imagePart';
  }
}
