import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/widgets/reading_page/more_settings/more_settings.dart';
import 'package:flutter/material.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';

Widget widgetTitle(String title, ReadingSettings? settings) {
  return Builder(builder: (context) {
    Widget settingsButton = settings == null
        ? const SizedBox(height: kWanxMinTouchTarget)
        : SizedBox(
            height: kWanxMinTouchTarget,
            child: IconButton(
              tooltip: L10n.of(context).settingsMoreSettings,
              onPressed: () => showMoreSettings(settings),
              icon: const Icon(Icons.settings),
            ),
          );
    return Column(
      children: [
        Row(
          children: [
            Flexible(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: WanxType.title1,
                  fontFamily: 'SourceHanSerif',
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
            const Spacer(),
            settingsButton,
          ],
        ),
        const Divider(),
      ],
    );
  });
}
