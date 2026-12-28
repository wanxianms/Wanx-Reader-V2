import 'package:anx_reader/widgets/common/container/filled_container.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart'
    show SmartDialog;

void showLoading() {
  SmartDialog.show(
    builder: (context) => Semantics(
      liveRegion: true,
      label: 'Loading',
      child: Center(
        child: FilledContainer(
          padding: const EdgeInsets.all(WanxSpace.xl),
          radius: WanxRadius.xl,
          child: const CircularProgressIndicator(),
        ),
      ),
    ),
  );
}
