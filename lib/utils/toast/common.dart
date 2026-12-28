import 'package:anx_reader/main.dart';
import 'package:anx_reader/widgets/common/container/filled_container.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:flutter/material.dart';
import 'package:fluttertoast/fluttertoast.dart';

class AnxToast {
  static FToast fToast = FToast();

  static void init(BuildContext context) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      fToast.init(context);
    });
  }

  static void show(String message, {Icon? icon, int duration = 2000}) {
    final theme = Theme.of(navigatorKey.currentContext!);
    Widget toast = Semantics(
      // Announce transient feedback to screen readers
      // (feedback.md: feedback must be accessible, not visual-only).
      liveRegion: true,
      container: true,
      label: message,
      child: ExcludeSemantics(
        child: FilledContainer(
          padding: const EdgeInsets.symmetric(
              horizontal: WanxSpace.md, vertical: WanxSpace.sm),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              icon ??
                  Icon(Icons.info_outline,
                      size: WanxIconSize.md,
                      color: theme.colorScheme.onSurface),
              const SizedBox(width: WanxSpace.md),
              Flexible(
                child: Text(
                  message,
                  style: theme.textTheme.bodyMedium
                      ?.copyWith(color: theme.colorScheme.onSurface),
                ),
              ),
            ],
          ),
        ),
      ),
    );

    // close previous toast
    fToast.removeQueuedCustomToasts();

    fToast.showToast(
      child: toast,
      gravity: ToastGravity.BOTTOM,
      toastDuration: Duration(milliseconds: duration),
    );
  }
}
