import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:flutter/material.dart';

/// Empty-bookshelf state with the two ways to add a first book.
class BookshelfTips extends StatelessWidget {
  const BookshelfTips({super.key, this.onImport, this.onGoSource});

  final VoidCallback? onImport;
  final VoidCallback? onGoSource;

  @override
  Widget build(BuildContext context) {
    return WanxStateView(
      icon: Icons.auto_stories_outlined,
      title: L10n.of(context).bookshelfTips_1,
      message: '${L10n.of(context).bookshelfTips_2}\n'
          '支持 EPUB / MOBI / AZW3 / FB2 / TXT / PDF，下载或导入后可离线阅读。',
      primaryLabel: onImport == null ? null : '导入本地书籍',
      onPrimary: onImport,
      secondaryLabel: onGoSource == null ? null : '去书源找书',
      onSecondary: onGoSource,
    );
  }
}
