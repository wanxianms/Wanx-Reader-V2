// [book-source] Shared presentation mapping for download states:
// one label / icon / tone / filter-group definition used by the
// download center, task detail and book detail, so the same state
// never reads differently on different screens. Pure UI mapping —
// no download logic lives here.
import 'package:anx_reader/book_source/models/download_task.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:flutter/material.dart';

String downloadStatusLabel(DownloadTaskStatus status) => switch (status) {
      DownloadTaskStatus.queued => '等待中',
      DownloadTaskStatus.preparing => '准备中',
      DownloadTaskStatus.downloading => '下载中',
      DownloadTaskStatus.paused => '已暂停',
      DownloadTaskStatus.waitingRetry => '待重试',
      DownloadTaskStatus.building => '生成电子书',
      DownloadTaskStatus.validating => '校验中',
      DownloadTaskStatus.importing => '加入书架',
      DownloadTaskStatus.completed => '已完成',
      DownloadTaskStatus.completedPartial => '部分完成',
      DownloadTaskStatus.failed => '失败',
      DownloadTaskStatus.cancelled => '已取消',
    };

IconData downloadStatusIcon(DownloadTaskStatus status) => switch (status) {
      DownloadTaskStatus.queued => Icons.schedule,
      DownloadTaskStatus.preparing => Icons.hourglass_top_outlined,
      DownloadTaskStatus.downloading => Icons.downloading,
      DownloadTaskStatus.paused => Icons.pause_circle_outline,
      DownloadTaskStatus.waitingRetry => Icons.replay,
      DownloadTaskStatus.building => Icons.auto_stories_outlined,
      DownloadTaskStatus.validating => Icons.fact_check,
      DownloadTaskStatus.importing => Icons.library_add,
      DownloadTaskStatus.completed => Icons.check_circle_outline,
      DownloadTaskStatus.completedPartial => Icons.warning_amber_outlined,
      DownloadTaskStatus.failed => Icons.error_outline,
      DownloadTaskStatus.cancelled => Icons.cancel_outlined,
    };

WanxTone downloadStatusTone(DownloadTaskStatus status) => switch (status) {
      DownloadTaskStatus.completed => WanxTone.success,
      DownloadTaskStatus.completedPartial ||
      DownloadTaskStatus.paused ||
      DownloadTaskStatus.waitingRetry =>
        WanxTone.warning,
      DownloadTaskStatus.failed => WanxTone.danger,
      DownloadTaskStatus.cancelled => WanxTone.neutral,
      DownloadTaskStatus.queued => WanxTone.neutral,
      _ => WanxTone.primary,
    };

/// Coarse filter groups for the download center. Every persisted
/// status belongs to exactly one group.
enum DownloadGroup { all, active, paused, completed, failed }

extension DownloadGroupX on DownloadGroup {
  String get label => switch (this) {
        DownloadGroup.all => '全部',
        DownloadGroup.active => '进行中',
        DownloadGroup.paused => '已暂停',
        DownloadGroup.completed => '已完成',
        DownloadGroup.failed => '失败/取消',
      };

  IconData get icon => switch (this) {
        DownloadGroup.all => Icons.list_alt,
        DownloadGroup.active => Icons.downloading,
        DownloadGroup.paused => Icons.pause_circle_outline,
        DownloadGroup.completed => Icons.check_circle_outline,
        DownloadGroup.failed => Icons.error_outline,
      };

  bool contains(DownloadTaskStatus status) => switch (this) {
        DownloadGroup.all => true,
        DownloadGroup.active => switch (status) {
            DownloadTaskStatus.queued ||
            DownloadTaskStatus.preparing ||
            DownloadTaskStatus.downloading ||
            DownloadTaskStatus.building ||
            DownloadTaskStatus.validating ||
            DownloadTaskStatus.importing =>
              true,
            _ => false,
          },
        DownloadGroup.paused => status == DownloadTaskStatus.paused ||
            status == DownloadTaskStatus.waitingRetry,
        DownloadGroup.completed => status == DownloadTaskStatus.completed ||
            status == DownloadTaskStatus.completedPartial,
        DownloadGroup.failed => status == DownloadTaskStatus.failed ||
            status == DownloadTaskStatus.cancelled,
      };
}

/// The group a status belongs to (never [DownloadGroup.all]).
DownloadGroup downloadGroupOf(DownloadTaskStatus status) {
  for (final group in DownloadGroup.values) {
    if (group != DownloadGroup.all && group.contains(status)) return group;
  }
  return DownloadGroup.failed;
}

/// Records bucketed into their filter sections for the 全部 view.
/// Every record lands in exactly one section (never
/// [DownloadGroup.all]), so rendering each section once can never
/// show the same task twice — the download page once rendered one
/// task five times while its counts said 1.
Map<DownloadGroup, List<DownloadTaskRecord>> groupDownloadTasks(
  List<DownloadTaskRecord> records,
  DownloadTaskStatus Function(DownloadTaskRecord) statusOf,
) {
  final sections = <DownloadGroup, List<DownloadTaskRecord>>{
    for (final group in DownloadGroup.values)
      if (group != DownloadGroup.all) group: [],
  };
  for (final record in records) {
    sections[downloadGroupOf(statusOf(record))]!.add(record);
  }
  return sections;
}

String chapterStatusLabel(DownloadChapterStatus status) => switch (status) {
      DownloadChapterStatus.pending => '待下载',
      DownloadChapterStatus.downloading => '下载中',
      DownloadChapterStatus.succeeded => '已完成',
      DownloadChapterStatus.failed => '失败',
      DownloadChapterStatus.skipped => '已跳过',
    };

IconData chapterStatusIcon(DownloadChapterRecord chapter) {
  if (chapter.isVolume) return Icons.folder_outlined;
  return switch (chapter.status) {
    DownloadChapterStatus.succeeded => Icons.check_circle_outline,
    DownloadChapterStatus.failed => Icons.error_outline,
    DownloadChapterStatus.downloading => Icons.downloading,
    DownloadChapterStatus.skipped => Icons.skip_next,
    DownloadChapterStatus.pending => Icons.schedule,
  };
}

WanxTone chapterStatusTone(DownloadChapterStatus status) => switch (status) {
      DownloadChapterStatus.succeeded => WanxTone.success,
      DownloadChapterStatus.failed => WanxTone.danger,
      DownloadChapterStatus.downloading => WanxTone.primary,
      DownloadChapterStatus.skipped => WanxTone.warning,
      DownloadChapterStatus.pending => WanxTone.neutral,
    };
