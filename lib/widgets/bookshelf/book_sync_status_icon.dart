import 'package:anx_reader/enums/book_sync_status.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:anx_reader/widgets/bookshelf/spining_sync_icon.dart';
import 'package:flutter/material.dart';
import 'package:iconsx_plus/iconsx_plus.dart';

class BookSyncStatusIcon extends StatelessWidget {
  const BookSyncStatusIcon({
    super.key,
    required this.syncStatus,
    this.iconSize = WanxIconSize.xs,
  });

  final BookSyncStatusEnum syncStatus;
  final double iconSize;

  /// Status colour in both appearances (never colour-only: the
  /// glyph shape differs per status and callers pair it with text).
  Color colorFor(ColorScheme scheme) {
    switch (syncStatus) {
      case BookSyncStatusEnum.localOnly:
        return WanxTone.warning.foreground(scheme);
      case BookSyncStatusEnum.remoteOnly:
        return scheme.onSurfaceVariant;
      case BookSyncStatusEnum.both:
        return WanxTone.success.foreground(scheme);
      case BookSyncStatusEnum.nonExistent:
        return scheme.error;
      case BookSyncStatusEnum.downloading:
        return scheme.primary;
      case BookSyncStatusEnum.uploading:
        return scheme.primary;
      case BookSyncStatusEnum.checking:
        return scheme.onSurfaceVariant;
    }
  }

  @override
  Widget build(BuildContext context) {
    final color = colorFor(Theme.of(context).colorScheme);
    Widget child = switch (syncStatus) {
      BookSyncStatusEnum.localOnly => Stack(
          children: [
            Center(
              child: Icon(
                Bootstrap.cloud,
                color: color,
                size: iconSize,
              ),
            ),
            Center(
              child: Icon(
                Bootstrap.x,
                color: color,
                size: iconSize * 0.7,
              ),
            ),
          ],
        ),
      BookSyncStatusEnum.remoteOnly => Stack(
          children: [
            Center(
              child: Icon(
                Bootstrap.cloud,
                color: color,
                size: iconSize,
              ),
            ),
            Center(
              child: Icon(
                Icons.sync,
                color: color,
                size: iconSize * 0.5,
              ),
            ),
          ],
        ),
      BookSyncStatusEnum.both => Icon(
          Bootstrap.cloud_check,
          color: color,
          size: iconSize,
        ),
      BookSyncStatusEnum.nonExistent => Icon(
          OctIcons.x_circle,
          color: color,
          size: iconSize * 0.8,
        ),
      BookSyncStatusEnum.downloading => Stack(
          children: [
            Center(
              child: SpiningSyncIcon(
                size: iconSize,
                color: color,
              ),
            ),
            Center(
              child: Icon(
                Bootstrap.arrow_down_short,
                color: color,
                size: iconSize * 0.7,
              ),
            ),
          ],
        ),
      BookSyncStatusEnum.uploading => Stack(
          children: [
            Center(
              child: SpiningSyncIcon(
                size: iconSize,
                color: color,
              ),
            ),
            Center(
              child: Icon(
                Bootstrap.arrow_up_short,
                color: color,
                size: iconSize * 0.7,
              ),
            ),
          ],
        ),
      BookSyncStatusEnum.checking => CircularProgressIndicator.adaptive(
          strokeWidth: 2,
        ),
    };
    final label = switch (syncStatus) {
      BookSyncStatusEnum.localOnly => '仅本地',
      BookSyncStatusEnum.remoteOnly => '仅云端',
      BookSyncStatusEnum.both => '本地与云端都有',
      BookSyncStatusEnum.nonExistent => '文件不存在',
      BookSyncStatusEnum.downloading => '正在下载',
      BookSyncStatusEnum.uploading => '正在上传',
      BookSyncStatusEnum.checking => '正在检查同步状态',
    };
    return Semantics(
      label: label,
      child: ExcludeSemantics(
        child: SizedBox(
          width: iconSize,
          height: iconSize,
          child: child,
        ),
      ),
    );
  }
}
