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
    DownloadTaskStatus.paused,
    DownloadTaskStatus.waitingRetry,
    DownloadTaskStatus.cancelled,
    DownloadTaskStatus.failed,
  },
  DownloadTaskStatus.validating: {
    DownloadTaskStatus.importing,
    DownloadTaskStatus.paused,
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

/// Whether chapter text is a login-locked fragment rather than the
/// full chapter: the source rule appends its own not-logged-in
/// notice (or the raw lock flag survives into the text). Such text
/// must never be cached or counted as a succeeded chapter: it was
/// fetched anonymously, and serving it from cache after the user
/// logs in makes the login look like it never took effect.
bool isLockedChapterFragment(String text) =>
    text.contains('【未登录') ||
    text.contains('请在书源「登录」') ||
    RegExp(r'"isChapterLock"\s*:\s*(true|"true")').hasMatch(text);

/// Coarse error classification for retry decisions / display.
/// Order matters: a 403 anti-bot message often also mentions 登录/验证,
/// and a Chinese 存储空间不足 message contains neither "storage" nor
/// "no space" — both used to be misclassified (403 as login_required,
/// storage-full as source_rule_error).
String classifyDownloadError(Object e) {
  final s = '$e'.toLowerCase();
  if (s.contains('cancel') || s.contains('已取消')) return 'cancelled';
  if (s.contains('partial_confirmation') ||
      s.contains('确认部分') ||
      s.contains('确认入库')) {
    return 'partial_confirmation_required';
  }
  if (s.contains('all_chapters_failed') || s.contains('全部章节下载失败')) {
    return 'all_chapters_failed';
  }
  // Storage first: FileSystemException text also matches file/network
  // heuristics below, and the Chinese message matches nothing else.
  if (s.contains('存储空间不足') ||
      s.contains('空间不足') ||
      s.contains('磁盘已满') ||
      s.contains('no space') ||
      s.contains('disk full') ||
      s.contains('storage_full') ||
      s.contains('storage full')) {
    return 'storage_full';
  }
  if (s.contains('书源已删除') || s.contains('source_deleted')) {
    return 'source_deleted';
  }
  if (s.contains('没有可恢复的章节') ||
      s.contains('没有可下载的章节') ||
      s.contains('no_chapters') ||
      s.contains('章节记录为空') ||
      s.contains('目录为空')) {
    return 'no_chapters';
  }
  // Import/EPUB failures first: their messages often also mention
  // 超时/校验 and must not be reclassified as network errors.
  if (s.contains('epub') && s.contains('校验')) {
    return 'epub_validation_error';
  }
  if (s.contains('导入失败')) return 'import_error';
  // 403 is an anti-bot / permission refusal, not a login wall; it
  // must be checked before the login keywords its message contains.
  // Word boundaries so chapter numbers (第403章) do not match.
  if (RegExp(r'\b403\b').hasMatch(s) ||
      s.contains('访问被拒绝') ||
      s.contains('反爬') ||
      s.contains('forbidden')) {
    return 'http_forbidden';
  }
  if (s.contains('验证码') || s.contains('captcha')) {
    return 'captcha_required';
  }
  if (s.contains('未登录片段') || s.contains('锁定片段') || s.contains('ischapterlock')) {
    return 'login_required';
  }
  if (RegExp(r'\b401\b').hasMatch(s) ||
      s.contains('登录失效') ||
      s.contains('需要登录') ||
      s.contains('未授权') ||
      s.contains('unauthorized') ||
      s.contains('login')) {
    return 'login_required';
  }
  if (RegExp(r'\b429\b').hasMatch(s) ||
      s.contains('请求过于频繁') ||
      s.contains('too many requests') ||
      s.contains('rate limit')) {
    return 'http_rate_limited';
  }
  if (s.contains('timeout') || s.contains('timed out') || s.contains('超时')) {
    return 'network_timeout';
  }
  if (s.contains('socket') ||
      s.contains('connection') ||
      s.contains('network') ||
      s.contains('handshake') ||
      s.contains('断网') ||
      s.contains('网络不可用') ||
      s.contains('连接失败')) {
    return 'network_unavailable';
  }
  if (RegExp(r'\b4\d\d\b').hasMatch(s)) return 'http_client_error';
  if (RegExp(r'\b5\d\d\b').hasMatch(s)) return 'http_server_error';
  // VIP before empty: a paywalled chapter often returns empty text,
  // and the paywall is the actionable cause.
  if (s.contains('vip') || s.contains('付费')) return 'vip_required';
  if (s.contains('empty') || s.contains('正文为空') || s.contains('内容为空')) {
    return 'empty_content';
  }
  if (s.contains('错误页') || s.contains('invalid content')) {
    return 'content_invalid';
  }
  if (s.contains('epub') && s.contains('构建')) return 'epub_build_error';
  // Tight substrings: bare 'file'/'import' also match profile /
  // important in unrelated rule errors.
  if (s.contains('filesystem') ||
      s.contains('file system') ||
      s.contains('no such file') ||
      s.contains('file not found') ||
      s.contains('permission denied')) {
    return 'file_io_error';
  }
  return 'source_rule_error';
}

/// Chinese user-facing summary per error code. Stored in
/// `error_message` (with the raw detail appended when it adds
/// information) so the download center never shows a bare English
/// exception, and used at display time for rows stored before this.
String downloadErrorLabelZh(String? errorCode) => switch (errorCode) {
      'cancelled' => '下载已取消',
      'partial_confirmation_required' => '部分章节下载失败，等待确认部分入库',
      'all_chapters_failed' => '全部章节下载失败，未加入书架',
      'network_timeout' => '网络超时，请检查网络后重试',
      'network_unavailable' => '网络不可用，请检查网络后重试',
      'http_forbidden' => '访问被拒绝（HTTP 403），可能触发反爬或需要验证',
      'login_required' => '需要登录或账号无网页阅读权益，请登录该书源并确认权益后重试',
      'captcha_required' => '需要完成验证码验证后重试',
      'http_rate_limited' => '请求过于频繁（HTTP 429），请稍后再试',
      'http_client_error' => '书源拒绝了请求（HTTP 4xx）',
      'http_server_error' => '书源服务器错误（HTTP 5xx），请稍后重试',
      'empty_content' => '章节正文为空',
      'no_chapters' => '没有可下载的章节记录，请重新下载',
      'storage_full' => '存储空间不足，请清理空间后重试',
      'epub_validation_error' => '生成的电子书校验失败，未加入书架',
      'epub_build_error' => '生成电子书失败',
      'vip_required' => '该内容需要付费或 VIP 权限',
      'content_invalid' => '书源返回了错误页或无效内容',
      'import_error' => '加入书架失败，已保留下载文件，可重试',
      'file_io_error' => '读写本地文件失败',
      'source_deleted' => '书源已删除，无法继续下载',
      'image_download_failed' => '部分章节图片下载失败',
      _ => '下载失败，可能是书源规则已失效',
    };

/// The Chinese message to persist for [error] classified as
/// [errorCode]: the label, plus the raw detail in parentheses when
/// the raw text is not already that label (truncated so a huge
/// exception cannot bloat the row).
String chineseDownloadErrorMessage(String errorCode, Object error) {
  final label = downloadErrorLabelZh(errorCode);
  var raw = '$error'.trim();
  // Strip the common Dart exception prefixes; they add no meaning.
  for (final prefix in const ['Bad state: ', 'Exception: ', 'StateError: ']) {
    if (raw.startsWith(prefix)) raw = raw.substring(prefix.length).trim();
  }
  if (raw.isEmpty || raw == label || label.contains(raw)) return label;
  if (raw.length > 300) raw = '${raw.substring(0, 300)}…';
  // Already a complete Chinese sentence: keep it as the stored text.
  if (RegExp(r'[一-鿿]').hasMatch(raw) && !raw.contains('Exception')) {
    return raw;
  }
  return '$label（$raw）';
}

/// Display text for a stored error: rows persisted before Chinese
/// storage may hold a bare English exception; prefix those with the
/// Chinese label for their code instead of showing them raw.
String displayDownloadError(String? errorCode, String? stored) {
  final text = stored?.trim() ?? '';
  if (text.isEmpty) {
    return errorCode == null ? '' : downloadErrorLabelZh(errorCode);
  }
  if (RegExp(r'[一-鿿]').hasMatch(text)) return text;
  return chineseDownloadErrorMessage(
      errorCode ?? classifyDownloadError(text), text);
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

/// Whether a finished chapter-download phase may build/import an EPUB.
/// A book with no succeeded chapter is never imported (an EPUB of
/// failure placeholders is not a book); a partially failed book is
/// imported only after the user confirmed keeping the partial result
/// (`download_tasks.user_confirmed_partial`, V2 plan 4.2/4.3).
enum DownloadImportDecision {
  importComplete,
  importPartial,
  allFailed,
  needsPartialConfirmation,
}

DownloadImportDecision evaluateDownloadImport({
  required int succeededChapters,
  required int failedChapters,
  required bool userConfirmedPartial,
}) {
  if (succeededChapters <= 0) return DownloadImportDecision.allFailed;
  if (failedChapters <= 0) return DownloadImportDecision.importComplete;
  return userConfirmedPartial
      ? DownloadImportDecision.importPartial
      : DownloadImportDecision.needsPartialConfirmation;
}

/// Exponential backoff with bounded jitter. [attempt] is 1-based for
/// the retry about to happen; [jitter] in [0,1) for testability.
Duration downloadRetryDelay(String errorCode, int attempt,
    {double jitter = 0}) {
  if (!isRetryableDownloadError(errorCode)) return Duration.zero;
  final baseMs = min(1000 << (attempt - 1).clamp(0, 3), 8000);
  final jitterMs = (jitter.clamp(0, 0.999) * 250).round();
  return Duration(milliseconds: baseMs + jitterMs);
}

/// What startup recovery should do with one interrupted task.
/// Pure decision so the policy is unit-testable without a database.
enum DownloadRecoveryAction {
  /// Resume from chapter cache (interrupted mid-flight, or a
  /// retryable network/server error parked in waitingRetry).
  resume,

  /// Leave parked for the user: the error needs a human decision or
  /// fix (partial confirmation, login, 403, captcha, storage, …).
  /// Auto-resuming these on every launch just hammers the source.
  waitForUser,

  /// The book already reached the bookshelf before the process died
  /// (importing + a library id): settle the task to completed /
  /// completedPartial instead of importing a second copy.
  settleImported,

  /// No chapter snapshot to resume from: fail with a clear reason
  /// instead of leaving the row stuck in an interrupted state.
  failNoChapters,
}

/// Error codes that must not auto-resume on launch.
const Set<String> nonAutoResumeErrorCodes = {
  'partial_confirmation_required',
  'all_chapters_failed',
  'login_required',
  'http_forbidden',
  'captcha_required',
  'http_rate_limited',
  'http_client_error',
  'empty_content',
  'no_chapters',
  'storage_full',
  'epub_validation_error',
  'epub_build_error',
  'vip_required',
  'content_invalid',
  'import_error',
  'file_io_error',
  'source_deleted',
  'source_rule_error',
  'cancelled',
};

DownloadRecoveryAction downloadRecoveryAction({
  required DownloadTaskStatus status,
  String? errorCode,
  required int chapterCount,
  required int succeededChapters,
  required int failedChapters,
  required int pendingChapters,
  bool hasLibraryBook = false,
}) {
  // Idempotent importing: the library row exists, so the import
  // already committed — settle, never re-import a duplicate.
  if (status == DownloadTaskStatus.importing && hasLibraryBook) {
    return DownloadRecoveryAction.settleImported;
  }
  if (chapterCount <= 0) return DownloadRecoveryAction.failNoChapters;
  // Every chapter already failed and none is left to try: refetching
  // all of them unprompted on each launch helps nobody.
  if (succeededChapters <= 0 && failedChapters > 0 && pendingChapters <= 0) {
    return DownloadRecoveryAction.waitForUser;
  }
  if (status == DownloadTaskStatus.waitingRetry &&
      errorCode != null &&
      nonAutoResumeErrorCodes.contains(errorCode)) {
    return DownloadRecoveryAction.waitForUser;
  }
  return DownloadRecoveryAction.resume;
}

/// Canonical form for identity comparison: legacy rows may store the
/// same book with a trailing slash, fragment, default port, or
/// reordered query parameters, and each variant used to become its
/// own download task (same book listed several times).
String normalizeDownloadUrl(String raw) {
  final value = raw.trim();
  if (value.isEmpty) return '';
  final uri = Uri.tryParse(value);
  if (uri == null || uri.host.isEmpty) {
    return value.replaceAll(RegExp(r'/+$'), '').toLowerCase();
  }
  var path = uri.path.replaceAll(RegExp(r'/+$'), '');
  if (path.isEmpty) path = '/';
  final query = uri.queryParametersAll.entries
      .expand((e) => e.value.map((v) => '${e.key}=$v'))
      .toList()
    ..sort();
  final port = uri.hasPort &&
          !((uri.scheme == 'http' && uri.port == 80) ||
              (uri.scheme == 'https' && uri.port == 443))
      ? ':${uri.port}'
      : '';
  return '${uri.scheme.toLowerCase()}://${uri.host.toLowerCase()}$port'
      '$path${query.isEmpty ? '' : '?${query.join('&')}'}';
}

String downloadTaskKey(String sourceUrl, String bookUrl) => sha256
    .convert(utf8.encode(
        '${normalizeDownloadUrl(sourceUrl)}\n${normalizeDownloadUrl(bookUrl)}'))
    .toString();

/// Identity of a task for de-duplication: same source+book, or the
/// same bookshelf copy (legacy duplicates that imported one book).
String downloadTaskIdentity(DownloadTaskRecord r) {
  final book = normalizeDownloadUrl(r.bookUrl);
  if (book.isNotEmpty) {
    return 'book:${normalizeDownloadUrl(r.sourceUrl)}\n$book';
  }
  final libraryId = (r.finalBookId ?? '').trim();
  if (libraryId.isNotEmpty) return 'library:$libraryId';
  return 'id:${r.id}';
}

bool _sameDownloadTask(DownloadTaskRecord a, DownloadTaskRecord b) {
  if (a.id == b.id || a.taskKey == b.taskKey) return true;
  if (downloadTaskIdentity(a) == downloadTaskIdentity(b)) return true;
  final aLibrary = (a.finalBookId ?? '').trim();
  final bLibrary = (b.finalBookId ?? '').trim();
  if (aLibrary.isNotEmpty && aLibrary == bLibrary) return true;
  // Legacy duplicates whose bookUrl carries a per-session query:
  // same source, same book/author and same chapter count is the
  // same download, however the address was spelled.
  return a.bookName.trim().isNotEmpty &&
      a.bookName.trim() == b.bookName.trim() &&
      a.author.trim() == b.author.trim() &&
      a.sourceName.trim().isNotEmpty &&
      a.sourceName.trim() == b.sourceName.trim() &&
      a.totalChapters > 0 &&
      a.totalChapters == b.totalChapters;
}

int _downloadTaskRank(DownloadTaskRecord r) => switch (r.status) {
      DownloadTaskStatus.completed => 60,
      DownloadTaskStatus.completedPartial => 55,
      DownloadTaskStatus.downloading ||
      DownloadTaskStatus.building ||
      DownloadTaskStatus.validating ||
      DownloadTaskStatus.importing ||
      DownloadTaskStatus.preparing =>
        50,
      DownloadTaskStatus.queued => 40,
      DownloadTaskStatus.paused || DownloadTaskStatus.waitingRetry => 30,
      DownloadTaskStatus.failed => 20,
      DownloadTaskStatus.cancelled => 10,
    };

/// Collapse duplicate rows for the same book into one record (the
/// most advanced / most recently updated), preserving input order.
/// Counts and cards must both come from this de-duplicated list.
List<DownloadTaskRecord> dedupeDownloadTasks(
    List<DownloadTaskRecord> records) {
  final kept = <DownloadTaskRecord>[];
  for (final record in records) {
    final index = kept.indexWhere((r) => _sameDownloadTask(r, record));
    if (index < 0) {
      kept.add(record);
      continue;
    }
    final current = kept[index];
    final better = _downloadTaskRank(record) > _downloadTaskRank(current) ||
        (_downloadTaskRank(record) == _downloadTaskRank(current) &&
            (record.updatedAt > current.updatedAt ||
                (record.updatedAt == current.updatedAt &&
                    record.completedChapters >
                        current.completedChapters)));
    if (better) kept[index] = record;
  }
  return kept;
}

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

  /// Last persisted `updated_at` (ms epoch); the optimistic-lock token
  /// for DAO transitions. 0 = not loaded from the database yet.
  int updatedAt;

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
    this.updatedAt = 0,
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
        totalChapters: (m['total_chapters'] as num?)?.toInt() ?? 0,
        completedChapters: (m['completed_chapters'] as num?)?.toInt() ?? 0,
        failedChapters: (m['failed_chapters'] as num?)?.toInt() ?? 0,
        skippedChapters: (m['skipped_chapters'] as num?)?.toInt() ?? 0,
        epubTempPath: m['epub_temp_path'] as String?,
        finalBookId: m['final_book_id'] as String?,
        errorCode: m['error_code'] as String?,
        errorMessage: m['error_message'] as String?,
        retryCount: (m['retry_count'] as num?)?.toInt() ?? 0,
        userConfirmedPartial: (m['user_confirmed_partial'] as num?) == 1,
        priority: (m['priority'] as num?)?.toInt() ?? 0,
        updatedAt: (m['updated_at'] as num?)?.toInt() ?? 0,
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
        chapterIndex: (m['chapter_index'] as num?)?.toInt() ?? 0,
        chapterUrl: (m['chapter_url'] as String?) ?? '',
        chapterTitle: (m['chapter_title'] as String?) ?? '',
        isVolume: (m['is_volume'] as num?) == 1,
        isVip: (m['is_vip'] as num?) == 1,
        status: DownloadChapterStatus.fromDb(m['status'] as String?),
        cachePath: m['cache_path'] as String?,
        contentHash: m['content_hash'] as String?,
        contentLength: (m['content_length'] as num?)?.toInt() ?? 0,
        retryCount: (m['retry_count'] as num?)?.toInt() ?? 0,
        errorCode: m['error_code'] as String?,
        errorMessage: m['error_message'] as String?,
      );
}
