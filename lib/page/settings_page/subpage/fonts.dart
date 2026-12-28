import 'package:anx_reader/widgets/common/container/filled_container.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:anx_reader/providers/fonts.dart';
import 'package:url_launcher/url_launcher_string.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';

class FontsSettingPage extends ConsumerWidget {
  const FontsSettingPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final fontList = ref.watch(fontsProvider);

    return Scaffold(
      appBar: AppBar(
        title: Text(L10n.of(context).downloadFonts),
      ),
      body: fontList.when(
        data: (fonts) {
          if (fonts.isEmpty) {
            return WanxStateView(
              icon: Icons.font_download_outlined,
              title: L10n.of(context).downloadFonts,
              message: '暂无可下载字体',
            );
          }

          return ListView.builder(
            itemCount: fonts.length,
            itemBuilder: (context, index) {
              final font = fonts[index];
              return FilledContainer(
                margin: const EdgeInsets.all(WanxSpace.sm),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (font.preview.isNotEmpty)
                      Semantics(
                        label: '${font.name} 字体预览',
                        image: true,
                        child: CachedNetworkImage(
                        color: Theme.of(context).colorScheme.onSurface,
                        imageUrl: 'https://fonts.anxcye.com/${font.preview}',
                        width: MediaQuery.of(context).size.width,
                        fit: BoxFit.cover,
                        placeholder: (context, url) => const WanxStateView(
                          icon: Icons.hourglass_top_outlined,
                          title: '正在加载字体预览…',
                          compact: true,
                        ),
                        errorWidget: (context, url, error) =>
                            const WanxStateView(
                          icon: Icons.broken_image_outlined,
                          title: '字体预览加载失败',
                          tone: WanxTone.danger,
                          compact: true,
                        ),
                        ),
                      ),
                    const Divider(),
                    Padding(
                      padding: const EdgeInsets.all(WanxSpace.lg),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            font.name,
                            style: const TextStyle(
                              fontSize: WanxType.headline,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          const SizedBox(height: WanxSpace.sm),
                          Text(font.desc),
                          const SizedBox(height: WanxSpace.sm),
                          Wrap(
                            alignment: WrapAlignment.end,
                            children: [
                              TextButton.icon(
                                onPressed: () {
                                  launchUrlString(
                                    font.official,
                                    mode: LaunchMode.externalApplication,
                                  );
                                },
                                icon: const Icon(Icons.link),
                                label: Text(
                                  L10n.of(context).fontOfficialWebsite,
                                  style: TextStyle(
                                    color: WanxSemantic.accentText(Theme.of(context).brightness),
                                    decoration: TextDecoration.underline,
                                  ),
                                ),
                              ),
                              TextButton.icon(
                                onPressed: () {
                                  launchUrlString(
                                    font.license.url,
                                    mode: LaunchMode.externalApplication,
                                  );
                                },
                                icon: const Icon(Icons.link),
                                label: Text(
                                  font.license.name,
                                  style: TextStyle(
                                    color: WanxSemantic.accentText(Theme.of(context).brightness),
                                    decoration: TextDecoration.underline,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: WanxSpace.lg),
                          _buildDownloadButton(context, ref, font),
                        ],
                      ),
                    ),
                  ],
                ),
              );
            },
          );
        },
        loading: () => const WanxStateView(
          icon: Icons.hourglass_top_outlined,
          title: '正在加载字体…',
        ),
        error: (error, stack) => WanxStateView(
          icon: Icons.error_outline,
          title: L10n.of(context).fontFailedToLoadFonts,
          message: '$error',
          tone: WanxTone.danger,
          primaryLabel: L10n.of(context).commonRetry,
          onPrimary: () => ref.invalidate(fontsProvider),
        ),
      ),
    );
  }

  Widget _buildDownloadButton(
    BuildContext context,
    WidgetRef ref,
    RemoteFontModel font,
  ) {
    final downloadState = ref.watch(fontDownloadsProvider)[font.id];
    final fontDownloads = ref.read(fontDownloadsProvider.notifier);
    final isAllFilesDownloaded =
        font.files.every((file) => fontDownloads.isDownloaded(font.id, file));

    if (isAllFilesDownloaded) {
      return ElevatedButton.icon(
          onPressed: null,
          icon: const Icon(Icons.check),
          label: Text(L10n.of(context).fontDownloaded));
    }

    if (downloadState != null) {
      switch (downloadState.status) {
        case DownloadStatus.downloading:
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              WanxProgressBar(
                value: downloadState.progress,
                semanticLabel: '下载字体 ${font.name}',
              ),
              const SizedBox(height: WanxSpace.sm),
              Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                      '${L10n.of(context).fontDownloading((downloadState.progress * 100).toStringAsFixed(1))}%'),
                  TextButton.icon(
                    onPressed: () => ref
                        .read(fontDownloadsProvider.notifier)
                        .pauseDownload(font.id),
                    icon: const Icon(Icons.pause),
                    label: Text(L10n.of(context).commonPause),
                  ),
                  TextButton.icon(
                    onPressed: () => ref
                        .read(fontDownloadsProvider.notifier)
                        .cancelDownload(font.id),
                    icon: const Icon(Icons.cancel),
                    label: Text(L10n.of(context).commonCancel),
                  ),
                ],
              ),
            ],
          );

        case DownloadStatus.paused:
          return Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                  '${L10n.of(context).fontCancelled((downloadState.progress * 100).toStringAsFixed(1))}%'),
              TextButton.icon(
                onPressed: () => ref
                    .read(fontDownloadsProvider.notifier)
                    .resumeDownload(font),
                icon: const Icon(Icons.play_arrow),
                label: Text(L10n.of(context).commonResume),
              ),
              TextButton.icon(
                onPressed: () => ref
                    .read(fontDownloadsProvider.notifier)
                    .cancelDownload(font.id),
                icon: const Icon(Icons.cancel),
                label: Text(L10n.of(context).commonCancel),
              ),
            ],
          );

        case DownloadStatus.failed:
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                  '${L10n.of(context).commonDownloadFailed}: ${downloadState.error}',
                  style: TextStyle(color: Theme.of(context).colorScheme.error)),
              const SizedBox(height: WanxSpace.sm),
              ElevatedButton.icon(
                onPressed: () => ref
                    .read(fontDownloadsProvider.notifier)
                    .startDownload(font),
                icon: const Icon(Icons.refresh),
                label: Text(L10n.of(context).commonRetry),
              ),
            ],
          );

        default:
          break;
      }
    }

    return ElevatedButton.icon(
      onPressed: () =>
          ref.read(fontDownloadsProvider.notifier).startDownload(font),
      icon: const Icon(Icons.download),
      label: Text(L10n.of(context).commonDownload),
    );
  }
}
