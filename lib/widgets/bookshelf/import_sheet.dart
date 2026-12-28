import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:flutter/material.dart';

/// Unified import entry: local book files, find books from sources,
/// or manage/import book sources. Presentation only — the actual
/// file picking and source import keep their existing flows.
class WanxImportSheet extends StatelessWidget {
  const WanxImportSheet({
    super.key,
    required this.onImportLocal,
    required this.onFindBooks,
    required this.onManageSources,
  });

  final VoidCallback onImportLocal;
  final VoidCallback onFindBooks;
  final VoidCallback onManageSources;

  static Future<void> show(
    BuildContext context, {
    required VoidCallback onImportLocal,
    required VoidCallback onFindBooks,
    required VoidCallback onManageSources,
  }) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => WanxImportSheet(
        onImportLocal: () {
          Navigator.pop(sheetContext);
          onImportLocal();
        },
        onFindBooks: () {
          Navigator.pop(sheetContext);
          onFindBooks();
        },
        onManageSources: () {
          Navigator.pop(sheetContext);
          onManageSources();
        },
      ),
    );
  }

  Widget _option(
    BuildContext context, {
    required IconData icon,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
    bool primary = false,
  }) {
    final theme = Theme.of(context);
    return Semantics(
      button: true,
      label: '$title。$subtitle',
      onTap: onTap,
      child: ExcludeSemantics(
        child: Card(
          color: primary
              ? theme.colorScheme.primaryContainer
              : theme.colorScheme.surfaceContainer,
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            child: ConstrainedBox(
              constraints:
                  const BoxConstraints(minHeight: kWanxMinTouchTarget),
              child: Padding(
                padding: const EdgeInsets.all(WanxSpace.lg),
                child: Row(
                  children: [
                    Container(
                      width: kWanxMinTouchTarget,
                      height: kWanxMinTouchTarget,
                      decoration: BoxDecoration(
                        color: primary
                            ? theme.colorScheme.primary
                            : theme.colorScheme.surfaceContainerHighest,
                        shape: BoxShape.circle,
                      ),
                      child: Icon(
                        icon,
                        color: primary
                            ? theme.colorScheme.onPrimary
                            : theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(width: WanxSpace.lg),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            title,
                            style: theme.textTheme.titleMedium
                                ?.copyWith(fontWeight: FontWeight.w700),
                          ),
                          const SizedBox(height: WanxSpace.xs),
                          Text(
                            subtitle,
                            style: theme.textTheme.bodySmall?.copyWith(
                                color: theme.colorScheme.onSurfaceVariant,
                                height: 1.4),
                          ),
                        ],
                      ),
                    ),
                    Icon(Icons.chevron_right,
                        color: theme.colorScheme.onSurfaceVariant),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
            WanxSpace.page, WanxSpace.sm, WanxSpace.page, WanxSpace.xl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Semantics(
              header: true,
              child: Text(
                '添加书籍',
                style: theme.textTheme.titleLarge
                    ?.copyWith(fontWeight: FontWeight.w700),
              ),
            ),
            const SizedBox(height: WanxSpace.xs),
            Text(
              '导入或下载后都保存在本地，可离线阅读。',
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
            const SizedBox(height: WanxSpace.lg),
            _option(
              context,
              icon: Icons.file_upload_outlined,
              title: '导入本地书籍',
              subtitle: '支持 EPUB / MOBI / AZW3 / FB2 / TXT / PDF，可多选',
              onTap: onImportLocal,
              primary: true,
            ),
            const SizedBox(height: WanxSpace.md),
            _option(
              context,
              icon: Icons.travel_explore,
              title: '去书源找书',
              subtitle: '在已启用书源里搜索，或从发现榜单挑书下载入书架',
              onTap: onFindBooks,
            ),
            const SizedBox(height: WanxSpace.md),
            _option(
              context,
              icon: Icons.rss_feed,
              title: '导入 / 管理书源',
              subtitle: '文件或粘贴导入 Legado 小说书源 JSON，启用、校验与登录',
              onTap: onManageSources,
            ),
          ],
        ),
      ),
    );
  }
}
