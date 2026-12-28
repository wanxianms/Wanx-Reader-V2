import 'dart:convert';
import 'dart:typed_data';

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/utils/save_img.dart';
import 'package:anx_reader/utils/get_path/get_temp_dir.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/utils/save_image_to_path.dart';
import 'package:anx_reader/utils/share_file.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:photo_view/photo_view.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';

class ImageViewer extends StatefulWidget {
  final String image;
  final String bookName;

  const ImageViewer({
    super.key,
    required this.image,
    required this.bookName,
  });

  @override
  State<ImageViewer> createState() => _ImageViewerState();
}

class _ImageViewerState extends State<ImageViewer> {
  late PhotoViewController _controller;

  @override
  void initState() {
    super.initState();
    _controller = PhotoViewController();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _handleScroll(PointerScrollEvent event) {
    final double scrollDelta = event.scrollDelta.dy;
    final double currentScale = _controller.scale ?? 1.0;

    // Adjust sensitivity: negative delta = zoom in, positive = zoom out
    final double scaleFactor = scrollDelta > 0 ? 0.95 : 1.05;
    final double newScale = currentScale * scaleFactor;

    // Apply the new scale with constraints
    _controller.scale = newScale;
  }

  @override
  Widget build(BuildContext context) {
    Uint8List? imageBytes;
    String? imgType;

    try {
      final List<String> parts = widget.image.split(',');
      String base64 = parts[1];
      imageBytes = base64Decode(base64);
      imgType = parts[0].split('/')[1].split(';')[0];
    } catch (e) {
      AnxLog.severe('Error decoding image: $e');
      return Scaffold(
        body: WanxStateView(
          icon: Icons.broken_image_outlined,
          title: widget.bookName,
          tone: WanxTone.danger,
        ),
      );
    }

    return Listener(
      onPointerSignal: (event) {
        if (event is PointerScrollEvent) {
          _handleScroll(event);
        }
      },
      child: Stack(
        children: [
          Semantics(
            image: true,
            label: widget.bookName,
            child: PhotoView(
            imageProvider: MemoryImage(imageBytes),
            controller: _controller,
            // Viewer chrome is fixed dark in both appearances so the
            // image itself is the brightest thing on screen.
            backgroundDecoration: const BoxDecoration(
                color: WanxSemantic.groupedBackgroundDark),
            loadingBuilder: (context, event) => const Center(
              child: CircularProgressIndicator(),
            ),
            minScale: PhotoViewComputedScale.contained * 0.8,
            maxScale: PhotoViewComputedScale.covered * 3,
            ),
          ),
          Positioned.fill(
            child: SafeArea(
              child: Padding(
                padding: const EdgeInsets.all(WanxSpace.xl20),
                child: Column(
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.start,
                      children: [
                        IconButton(
                          tooltip: MaterialLocalizations.of(context)
                              .closeButtonTooltip,
                          style: IconButton.styleFrom(
                            backgroundColor: WanxSemantic
                                .groupedBackgroundDark
                                .withAlpha(160),
                            foregroundColor: WanxSemantic.labelDark,
                          ),
                          onPressed: () => Navigator.pop(context),
                          icon: const Icon(Icons.close),
                        ),
                      ],
                    ),
                    const Spacer(),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        IconButton(
                          tooltip: L10n.of(context).commonDownload,
                          style: IconButton.styleFrom(
                            backgroundColor: WanxSemantic
                                .groupedBackgroundDark
                                .withAlpha(160),
                            foregroundColor: WanxSemantic.labelDark,
                          ),
                          onPressed: () {
                            SaveImg.downloadImg(
                                imageBytes!, imgType!, widget.bookName);
                          },
                          icon: const Icon(Icons.download),
                        ),
                        IconButton(
                          tooltip: L10n.of(context).readingPageShareShare,
                          style: IconButton.styleFrom(
                            backgroundColor: WanxSemantic
                                .groupedBackgroundDark
                                .withAlpha(160),
                            foregroundColor: WanxSemantic.labelDark,
                          ),
                          onPressed: () async {
                            final path = await saveB64ImageToPath(
                              widget.image,
                              (await getAnxTempDir()).path,
                              "AnxReader_${widget.bookName}",
                            );

                            await shareFile(filePath: path);
                          },
                          icon: const Icon(Icons.share),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
