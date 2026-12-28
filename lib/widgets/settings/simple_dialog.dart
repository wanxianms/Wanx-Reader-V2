import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:flutter/material.dart';
import 'package:anx_reader/main.dart';

Future<dynamic> showSimpleDialog(
    String title, Function saveToPrefs, List<Widget> children) {
  final context = navigatorKey.currentContext!;
  return showDialog(
      context: context,
      builder: (BuildContext context) {
        return SimpleDialog(
          title: Text(title),
          children: children,
        );
      });
}

Widget dialogOption(String name, String value, Function saveToPrefs,
    {bool selected = false}) {
  final context = navigatorKey.currentContext!;
  return SimpleDialogOption(
    onPressed: () async {
      saveToPrefs(value);
      Navigator.pop(context);
    },
    child: Semantics(
      selected: selected,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: kWanxMinTouchTarget),
        child: Row(
          children: [
            Expanded(child: Text(name)),
            if (selected)
              Icon(Icons.check,
                  size: WanxIconSize.md,
                  color: Theme.of(context).colorScheme.primary),
          ],
        ),
      ),
    ),
  );
}
