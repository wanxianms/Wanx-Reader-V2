import 'dart:io';

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/utils/save_file_to_download.dart';
import 'package:anx_reader/utils/get_path/log_file.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

class LogPage extends StatefulWidget {
  const LogPage({super.key});

  @override
  State<LogPage> createState() => _LogPageState();
}

class _LogPageState extends State<LogPage> {
  List<String> logs = [];

  @override
  void initState() {
    initData();
    super.initState();
  }

  Future<void> initData() async {
    // 日志文件可能被另一个实例独占/不可读，读取失败不应把异常抛给全局错误处理
    List<String> loaded = [];
    try {
      final File logFile = await getLogFile();
      loaded = logFile.readAsLinesSync().reversed.toList();
    } catch (e) {
      AnxLog.info('LogPage: failed to read log file: $e');
    }
    if (!mounted) return;
    setState(() {
      logs = loaded;
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(L10n.of(context).settingsAdvancedLog),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: L10n.of(context).commonRefresh,
            onPressed: () {
              initData();
            },
          ),
          IconButton(
              onPressed: () => showMoreAction(context),
              tooltip: L10n.of(context).more,
              icon: const Icon(Icons.more_vert)),
        ],
      ),
      body: logs.isEmpty
          ? const WanxStateView(
              icon: Icons.article_outlined,
              title: '暂无日志',
            )
          : ListView(
              children: [for (final log in logs) logItem(log, context)],
            ),
    );
  }

  void showMoreAction(BuildContext context) {
    showMenu(
      context: context,
      position: RelativeRect.fromLTRB(
        MediaQuery.of(context).size.width,
        MediaQuery.of(context).padding.top + kToolbarHeight,
        0.0,
        0.0,
      ),
      items: [
        PopupMenuItem(
          onTap: () => clearLog(),
          child: Row(
            children: [
              const Icon(Icons.delete),
              const SizedBox(width: WanxSpace.md),
              Expanded(
                  child:
                      Text(L10n.of(context).settingsAdvancedLogClearLog)),
            ],
          ),
        ),
        PopupMenuItem(
          onTap: () => exportLog(),
          child: Row(
            children: [
              const Icon(Icons.file_upload_outlined),
              const SizedBox(width: WanxSpace.md),
              Expanded(
                  child:
                      Text(L10n.of(context).settingsAdvancedLogExportLog)),
            ],
          ),
        )
      ],
    );
  }

  Future<void> clearLog() async {
    Navigator.pop(context);
    AnxLog.clear();
    initData();
  }

  Future<void> exportLog() async {
    Navigator.pop(context);
    try {
      File logFile = await getLogFile();
      // SaveFileDialogParams params = SaveFileDialogParams(
      //   sourceFilePath: logFile.path,
      // );
      // await FlutterFileDialog.saveFile(params: params);
      String fileName =
          'AnxReader-Log-${DateTime.now().year}-${DateTime.now().month}-${DateTime.now().day}.txt';
      String? filePath = await saveFileToDownload(
          bytes: await logFile.readAsBytes(),
          fileName: fileName,
          mimeType: 'text/plain');

      AnxToast.show("saved $filePath");
    } catch (e) {
      // 日志文件不可读（被占用/无权限）时给出提示即可，不要抛出异常
      AnxLog.info('LogPage: failed to export log file: $e');
      AnxToast.show('Failed to export log: $e');
    }
  }
}

Widget logItem(String logStr, BuildContext context) {
  final log = AnxLog.parse(logStr);
  return SelectionArea(
      child: Container(
    padding: const EdgeInsets.all(WanxSpace.xl20),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          padding: const EdgeInsets.fromLTRB(WanxSpace.sm, WanxSpace.xs, WanxSpace.sm, WanxSpace.xs),
          decoration: BoxDecoration(
            color: log.color,
            borderRadius: BorderRadius.circular(WanxRadius.pill),
          ),
          child: Text(log.level.name,
              style: const TextStyle(
                  color: WanxSemantic.labelDark,
                  fontSize: WanxType.subhead,
                  fontWeight: FontWeight.bold)),
        ),
        Text(log.time.toString()),
        const SizedBox(height: WanxSpace.xs),
        Text(log.message),
        Row(
          children: [
            const Spacer(),
            TextButton(
              onPressed: () {
                Clipboard.setData(ClipboardData(text: logStr));
              },
              child: Text(L10n.of(context).commonCopy),
            ),
          ],
        ),
        const Divider(),
      ],
    ),
  ));
}
