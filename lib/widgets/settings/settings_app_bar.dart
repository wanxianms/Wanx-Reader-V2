import 'package:flutter/material.dart';

AppBar settingsAppBar(String title, BuildContext context) {
  return AppBar(
    leading: IconButton(
      icon: const Icon(Icons.arrow_back),
      tooltip: MaterialLocalizations.of(context).backButtonTooltip,
      onPressed: () {
        Navigator.pop(context);
      },
    ),
    title: Text(title),
  );
}
