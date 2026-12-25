// [book-source] V2 persisted download task model + state machine.
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

enum DownloadTaskStatus {
  queued,
  preparing,
  downloading,
  paused,
  waitingRetry,
  building,
  validating,
  importing,
  completed,
  completedPartial,
  failed,
  cancelled;

  String get dbValue => switch (this) {
        DownloadTaskStatus.waitingRetry => 'waiting_retry',
        DownloadTaskStatus.completedPartial => 'completed_partial',
        _ => name,
      };

  static DownloadTaskStatus fromDb(String? v) => switch (v) {
        'waiting_retry' => DownloadTaskStatus.waitingRetry,
        'completed_partial' => DownloadTaskStatus.completedPartial,
        _ => DownloadTaskStatus.values.firstWhere(
            (e) => e.name == v,
            orElse: () => DownloadTaskStatus.failed,
          ),
      };

  bool get isTerminal =>
      this == completed || this == completedPartial || this == cancelled;
  bool get isInterruptedCandidate =>
      this == preparing ||
      this == downloading ||
      this == building ||
      this == validating ||
      this == importing ||
      this == queued ||
      this == waitingRetry;
}

/// Legal transitions; UI/coordinator must go through [canTransitionTo].
const Map<DownloadTaskStatus, Set<DownloadTaskStatus>>
    downloadTaskTransitions = {
  DownloadTaskStatus.queued: {
    DownloadTaskStatus.preparing,
    DownloadTaskStatus.paused,
    DownloadTaskStatus.cancelled,
    DownloadTaskStatus.failed,
  },
  DownloadTaskStatus.preparing: {
    DownloadTaskStatus.downloading,
    DownloadTaskStatus.paused,
    DownloadTaskStatus.waitingRetry,
    DownloadTaskStatus.cancelled,
    DownloadTaskStatus.failed,
  },
  DownloadTaskStatus.downloading: {
    DownloadTaskStatus.paused,
    DownloadTaskStatus.waitingRetry,
    DownloadTaskStatus.building,
    DownloadTaskStatus.cancelled,
    DownloadTaskStatus.failed,
  },
  DownloadTaskStatus.paused: {
    DownloadTaskStatus.queued,
    DownloadTaskStatus.downloading,
    DownloadTaskStatus.cancelled,
  },
  DownloadTaskStatus.waitingRetry: {
    DownloadTaskStatus.queued,
    DownloadTaskStatus.downloading,
    DownloadTaskStatus.paused,
    DownloadTaskStatus.cancelled,
    DownloadTaskStatus.failed,
  },
  DownloadTaskStatus.building: {
    DownloadTaskStatus.validating,
    DownloadTaskStatus.waitingRetry,
    DownloadTaskStatus.cancelled,
    DownloadTaskStatus.failed,
  },
  DownloadTaskStatus.validating: {
    DownloadTaskStatus.importing,
    DownloadTaskStatus.waitingRetry,
    DownloadTaskStatus.cancelled,
    DownloadTaskStatus.failed,
  },
  DownloadTaskStatus.importing: {
    DownloadTaskStatus.completed,
    DownloadTaskStatus.completedPartial,
    DownloadTaskStatus.waitingRetry,
    DownloadTaskStatus.failed,
  },
  DownloadTaskStatus.completed: {},
  DownloadTaskStatus.completedPartial: {DownloadTaskStatus.queued},
  DownloadTaskStatus.failed: {
    DownloadTaskStatus.queued,
    DownloadTaskStatus.cancelled,
  },
  DownloadTaskStatus.cancelled: {DownloadTaskStatus.queued},
};

extension DownloadTaskStatusX on DownloadTaskStatus {
  bool canTransitionTo(DownloadTaskStatus next) =>
      this == next ||
      (downloadTaskTransitions[this]?.contains(next) ?? false);
}

enum DownloadChapterStatus {
  pending,
  downloading,
  succeeded,
  failed,
  skipped;

  static DownloadChapterStatus fromDb(String? v) =>
      DownloadChapterStatus.values.firstWhere((e) => e.name == v,
          orElse: () => DownloadChapterStatus.pending);
}

/// Coarse error classification for retry decisions / display.
String classifyDownloadError(Object e) {
  final s = '$e'.toLowerCase();
  if (s.contains('timeout') || s.contains('timed out')) {
    return 'network_timeout';
  }
  if (s.contains('socket') ||
      s.contains('connection') ||
      s.contains('network') ||
      s.contains('handshake')) {
    return 'network_unavailable';
  }
  if (s.contains('401') || s.contains('403') || s.contains('login')) {
    return 'login_required';
  }
  if (RegExp(r'\b4\d\d\b').hasMatch(s)) return 'http_client_error';
  if (RegExp(r'\b5\d\d\b').hasMatch(s)) return 'http_server_error';
  if (s.contains('empty') || s.contains('正文为空')) return 'empty_content';
  if (s.contains('no space') || s.contains('storage')) return 'storage_full';
  if (s.contains('epub') && s.contains('校验')) {
    return 'epub_validation_error';
  }
  if (s.contains('vip') || s.contains('付费')) return 'vip_required';
  if (s.contains('登录失效') || s.contains('需要登录')) {
    return 'login_required';
  }
  if (s.contains('错误页') || s.contains('invalid content')) {
    return 'content_invalid';
  }
  if (s.contains('epub') && s.contains('构建')) return 'epub_build_error';
  if (s.contains('导入失败') || s.contains('import')) return 'import_error';
  if (s.contains('filesystem') || s.contains('file')) return 'file_io_error';
  return 'source_rule_error';
}


/// Total attempts (first try + retries) by classified error, per the
/// V2 plan: timeouts retry most, rule/login/empty errors do not
/// auto-retry (they need user/source fixes, not hammering).
int maxDownloadAttempts(String errorCode) => switch (errorCode) {
      'network_timeout' => 4,
      'network_unavailable' || 'http_server_error' => 3,
      _ => 1,
    };

bool isRetryableDownloadError(String errorCode) =>
    maxDownloadAttempts(errorCode) > 1;

/// Exponential backoff with bounded jitter. [attempt] is 1-based for
/// the retry about to happen; [jitter] in [0,1) for testability.
Duration downloadRetryDelay(String errorCode, int attempt,
    {double jitter = 0}) {
  if (!isRetryableDownloadError(errorCode)) return Duration.zero;
  final baseMs = min(1000 << (attempt - 1).clamp(0, 3), 8000);
  final jitterMs = (jitter.clamp(0, 0.999) * 250).round();
  return Duration(milliseconds: baseMs + jitterMs);
}

String downloadTaskKey(String sourceUrl, String bookUrl) =>
    sha256.convert(utf8.encode('$sourceUrl\n$bookUrl')).toString();

class DownloadTaskRecord {
  final String id;
  final String taskKey;
  final String sourceUrl;
  final String sourceName;
  final String bookUrl;
  final String bookName;
  final String author;
  final String coverUrl;
  final String intro;
  final String tocUrl;
  DownloadTaskStatus status;
  int totalChapters;
  int completedChapters;
  int failedChapters;
  int skippedChapters;
  String? epubTempPath;
  String? finalBookId;
  String? errorCode;
  String? errorMessage;
  int retryCount;
  bool userConfirmedPartial;
  int priority;

  DownloadTaskRecord({
    required this.id,
    required this.taskKey,
    required this.sourceUrl,
    this.sourceName = '',
    required this.bookUrl,
    this.bookName = '',
    this.author = '',
    this.coverUrl = '',
    this.intro = '',
    this.tocUrl = '',
    this.status = DownloadTaskStatus.queued,
    this.totalChapters = 0,
    this.completedChapters = 0,
    this.failedChapters = 0,
    this.skippedChapters = 0,
    this.epubTempPath,
    this.finalBookId,
    this.errorCode,
    this.errorMessage,
    this.retryCount = 0,
    this.userConfirmedPartial = false,
    this.priority = 0,
  });

  factory DownloadTaskRecord.fromMap(Map<String, Object?> m) =>
      DownloadTaskRecord(
        id: m['id'] as String,
        taskKey: m['task_key'] as String,
        sourceUrl: (m['source_url'] as String?) ?? '',
        sourceName: (m['source_name'] as String?) ?? '',
        bookUrl: (m['book_url'] as String?) ?? '',
        bookName: (m['book_name'] as String?) ?? '',
        author: (m['author'] as String?) ?? '',
        coverUrl: (m['cover_url'] as String?) ?? '',
        intro: (m['intro'] as String?) ?? '',
        tocUrl: (m['toc_url'] as String?) ?? '',
        status: DownloadTaskStatus.fromDb(m['status'] as String?),
        totalChapters: (m['total_chapters'] as int?) ?? 0,
        completedChapters: (m['completed_chapters'] as int?) ?? 0,
        failedChapters: (m['failed_chapters'] as int?) ?? 0,
        skippedChapters: (m['skipped_chapters'] as int?) ?? 0,
        epubTempPath: m['epub_temp_path'] as String?,
        finalBookId: m['final_book_id'] as String?,
        errorCode: m['error_code'] as String?,
        errorMessage: m['error_message'] as String?,
        retryCount: (m['retry_count'] as int?) ?? 0,
        userConfirmedPartial: (m['user_confirmed_partial'] as int?) == 1,
        priority: (m['priority'] as int?) ?? 0,
      );
}

class DownloadChapterRecord {
  final String taskId;
  final int chapterIndex;
  final String chapterUrl;
  final String chapterTitle;
  final bool isVolume;
  final bool isVip;
  DownloadChapterStatus status;
  String? cachePath;
  String? contentHash;
  int contentLength;
  int retryCount;
  String? errorCode;
  String? errorMessage;

  DownloadChapterRecord({
    required this.taskId,
    required this.chapterIndex,
    required this.chapterUrl,
    required this.chapterTitle,
    this.isVolume = false,
    this.isVip = false,
    this.status = DownloadChapterStatus.pending,
    this.cachePath,
    this.contentHash,
    this.contentLength = 0,
    this.retryCount = 0,
    this.errorCode,
    this.errorMessage,
  });

  factory DownloadChapterRecord.fromMap(Map<String, Object?> m) =>
      DownloadChapterRecord(
        taskId: m['task_id'] as String,
        chapterIndex: (m['chapter_index'] as int?) ?? 0,
        chapterUrl: (m['chapter_url'] as String?) ?? '',
        chapterTitle: (m['chapter_title'] as String?) ?? '',
        isVolume: (m['is_volume'] as int?) == 1,
        isVip: (m['is_vip'] as int?) == 1,
        status: DownloadChapterStatus.fromDb(m['status'] as String?),
        cachePath: m['cache_path'] as String?,
        contentHash: m['content_hash'] as String?,
        contentLength: (m['content_length'] as int?) ?? 0,
        retryCount: (m['retry_count'] as int?) ?? 0,
        errorCode: m['error_code'] as String?,
        errorMessage: m['error_message'] as String?,
      );
}
