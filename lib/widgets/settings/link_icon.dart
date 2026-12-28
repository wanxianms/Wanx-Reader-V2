import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

Widget linkIcon({
  required Widget icon,
  required String url,
  required LaunchMode mode,
  double size = WanxIconSize.xl,
  String tooltip = '打开链接',
}) {
  return IconButton(
    tooltip: tooltip,
    onPressed: () => launchUrl(
      Uri.parse(url),
      mode: mode,
    ),
    icon: SizedBox(
      width: size,
      height: size,
      child: icon,
    ),
  );
}
