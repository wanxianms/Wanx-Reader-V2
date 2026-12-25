import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:flutter/material.dart';

class BookshelfTips extends StatelessWidget {
  const BookshelfTips({super.key, this.onImport, this.onGoSource});

  /// V2 empty-shelf guidance actions.
  final VoidCallback? onImport;
  final VoidCallback? onGoSource;

  final TextStyle textStyleBig = const TextStyle(
    fontSize: 20,
    fontWeight: FontWeight.bold,
  );
  final TextStyle textStyle = const TextStyle(
    fontSize: 15,
  );

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const Text('(´。＿。｀)',
              style: TextStyle(
                  fontSize: 50,
                  fontWeight: FontWeight.bold,
                  color: Colors.grey)),
          const SizedBox(height: 50),
          Text(
            L10n.of(context).bookshelfTips_1,
            style: textStyleBig,
          ),
          const SizedBox(height: 10),
          Text(
            L10n.of(context).bookshelfTips_2,
            style: textStyle,
          ),
          if (onImport != null || onGoSource != null) ...[
            const SizedBox(height: 28),
            Wrap(
              spacing: 12,
              runSpacing: 12,
              alignment: WrapAlignment.center,
              children: [
                if (onImport != null)
                  FilledButton.icon(
                    onPressed: onImport,
                    icon: const Icon(Icons.file_upload_outlined),
                    label: const Text('导入本地书籍'),
                  ),
                if (onGoSource != null)
                  OutlinedButton.icon(
                    onPressed: onGoSource,
                    icon: const Icon(Icons.travel_explore),
                    label: const Text('去书源找书'),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            const Text(
              '支持 EPUB / MOBI / AZW3 / FB2 / TXT / PDF，'
              '下载或导入后可离线阅读',
              style: TextStyle(fontSize: 13, color: Colors.grey),
              textAlign: TextAlign.center,
            ),
          ],
        ],
      ),
    );
  }
}
