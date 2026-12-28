import 'dart:math';

import 'package:anx_reader/enums/excerpt_share_template.dart';
import 'package:anx_reader/models/font_model.dart';
import 'package:flutter/material.dart';
import 'package:mongol/mongol.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';

class ExcerptShareCard extends StatelessWidget {
  final String bookTitle;
  final String author;
  final String excerpt;
  final String? chapter;
  final ExcerptShareTemplateEnum template;
  final FontModel font;
  final Color textColor;
  final Color backgroundColor;
  final String? backgroundImage;

  const ExcerptShareCard({
    super.key,
    required this.bookTitle,
    required this.author,
    required this.excerpt,
    this.chapter,
    required this.template,
    required this.font,
    required this.textColor,
    required this.backgroundColor,
    this.backgroundImage,
  });

  @override
  Widget build(BuildContext context) {
    Widget child = switch (template) {
      ExcerptShareTemplateEnum.simpleTemplate => _buildSimpleTemplate(),
      ExcerptShareTemplateEnum.elegantTemplate => _buildElegantTemplate(),
      ExcerptShareTemplateEnum.verticalTemplate => _buildModernTemplate(),
      ExcerptShareTemplateEnum.defaultTemplate => _buildDefaultTemplate(),
    };

    return Semantics(
      label: '$bookTitle $excerpt',
      child: RepaintBoundary(
      child: Container(
        width: 500,
        decoration: BoxDecoration(
          color: backgroundColor,
          borderRadius: BorderRadius.circular(WanxRadius.sm),
          boxShadow: [
            BoxShadow(
              color: Theme.of(context).colorScheme.scrim.withAlpha(115),
              blurRadius: 10,
              offset: const Offset(0, 5),
            ),
          ],
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(WanxRadius.sm),
          child: child,
        ),
      ),
      ),
    );
  }

  TextStyle _getTextStyle() {
    FontWeight weight = FontWeight.normal;
    final path = font.path.split('/').last;
    switch (font.name) {
      case 'system':
        return TextStyle(
          color: textColor,
          fontWeight: weight,
        );
      default:
        if (path.contains('SourceHanSerifSC')) {
          return TextStyle(
            color: textColor,
            fontWeight: weight,
            fontFamily: 'SourceHanSerif',
          );
        } else {
          return TextStyle(
            color: textColor,
            fontWeight: weight,
            fontFamily: path,
          );
        }
    }
  }

  Widget _getAnxReaderLogo({double fontSize = WanxType.caption1, Color? color}) {
    color ??= textColor;
    return Text(
      'Wanx Reader',
      style: TextStyle(
        fontSize: fontSize,
        fontWeight: FontWeight.w500,
        color: color,
      ),
    );
  }

  Widget _getContent({bool verticle = false}) {
    if (verticle) {
      return LayoutBuilder(builder: (context, constraints) {
        final textPainter = TextPainter(
          text: TextSpan(
              text: excerpt,
              style: _getTextStyle().copyWith(
                fontSize: WanxType.headline,
                height: 1.1,
                letterSpacing: 5,
              )),
          textDirection: TextDirection.ltr,
          textAlign: TextAlign.start,
        );
        textPainter.layout(maxWidth: 300);
        final square = textPainter.size.width * textPainter.size.height * 5;
        final maxHeight = sqrt(square);

        return SizedBox(
          height: maxHeight,
          child: MongolText(
            excerpt,
            style: _getTextStyle().copyWith(
              fontSize: WanxType.headline,
              height: 1.1,
              letterSpacing: 5,
            ),
          ),
        );
      });
    } else {
      return Text(
        excerpt,
        style: _getTextStyle().copyWith(
          fontSize: WanxType.headline,
          height: 2,
        ),
      );
    }
  }

  Widget _getTitleText({
    TextAlign textAlign = TextAlign.start,
    TextDirection textDirection = TextDirection.ltr,
    bool verticle = false,
    double fontSize = WanxType.title3,
    Color? color,
  }) {
    color ??= textColor;
    if (verticle) {
      return ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: 350,
        ),
        child: MongolText(
          bookTitle,
          style: _getTextStyle().copyWith(
            fontSize: fontSize,
            fontWeight: FontWeight.bold,
            color: color,
            height: 1.3,
            letterSpacing: 5,
          ),
        ),
      );
    } else {
      return Text(
        bookTitle,
        textAlign: textAlign,
        textDirection: textDirection,
        style: _getTextStyle().copyWith(
          fontSize: fontSize,
          fontWeight: FontWeight.bold,
          color: color,
        ),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      );
    }
  }

  Widget _getChapterText({
    String leading = '—— ',
    bool verticle = false,
    double textSize = WanxType.subhead,
  }) {
    if (chapter == null || chapter!.isEmpty) {
      return const SizedBox.shrink();
    }
    if (verticle) {
      return ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 350),
        child: MongolText(
          '$leading$chapter',
          style: _getTextStyle().copyWith(
            fontSize: textSize,
          ),
        ),
      );
    } else {
      return Text(
        '$leading$chapter',
        style: _getTextStyle().copyWith(
          fontSize: textSize,
        ),
      );
    }
  }

  Widget _getAuthorText({
    bool verticle = false,
    double textSize = WanxType.subhead,
    Color? color,
  }) {
    color ??= textColor;
    if (verticle) {
      return ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 350),
        child: MongolText(
          author,
          style: _getTextStyle().copyWith(
            fontSize: textSize,
            color: color,
          ),
        ),
      );
    } else {
      return Text(
        author,
        style: _getTextStyle().copyWith(
          fontSize: textSize,
          color: color,
        ),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      );
    }
  }

  Widget _buildDefaultTemplate() {
    return Container(
      padding: const EdgeInsets.all(WanxSpace.xl),
      decoration: BoxDecoration(
        image: backgroundImage != null
            ? DecorationImage(
                image: AssetImage(backgroundImage!),
                fit: BoxFit.cover,
                colorFilter: ColorFilter.mode(
                  backgroundColor.withAlpha(100),
                  BlendMode.dstATop,
                ),
              )
            : null,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          _getContent(),
          Row(
            children: [
              const Spacer(),
              _getChapterText(),
            ],
          ),
          const SizedBox(height: WanxSpace.lg),
          Divider(thickness: 1, color: textColor.withAlpha(80)),
          const SizedBox(height: WanxSpace.lg),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _getTitleText(),
                    const SizedBox(height: WanxSpace.xs),
                    _getAuthorText(),
                  ],
                ),
              ),
              _getAnxReaderLogo(),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildSimpleTemplate() {
    return Container(
      padding: const EdgeInsets.all(WanxSpace.xl),
      decoration: BoxDecoration(
        color: backgroundColor,
        image: backgroundImage != null
            ? DecorationImage(
                image: AssetImage(backgroundImage!),
                fit: BoxFit.cover,
                colorFilter: ColorFilter.mode(
                  backgroundColor.withAlpha(100),
                  BlendMode.dstATop,
                ),
              )
            : null,
      ),
      child: Column(
        children: [
          Row(
            children: [
              Expanded(child: _getTitleText()),
              const SizedBox(width: WanxSpace.lg),
              _getChapterText(),
              const SizedBox(width: WanxSpace.lg),
              _getAuthorText(),
            ],
          ),
          const SizedBox(height: WanxSpace.xl20),
          Stack(
            children: [
              Positioned(
                top: -15,
                left: 0,
                child: Icon(
                  Icons.format_quote,
                  size: WanxSpace.xxl * 2,
                  color: textColor.withAlpha(40),
                ),
              ),
              _getContent(),
              Positioned(
                bottom: 0,
                right: 0,
                child: Transform.rotate(
                  angle: 3.14,
                  child: Icon(
                    Icons.format_quote,
                    size: WanxSpace.xxl * 2,
                    color: textColor.withAlpha(40),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: WanxSpace.xl),
          Column(
            children: [
              Row(
                children: [
                  Spacer(),
                  _getAnxReaderLogo(),
                ],
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildElegantTemplate() {
    return Column(
      children: [
        Container(
            padding: const EdgeInsets.all(WanxSpace.xl),
            decoration: BoxDecoration(
              color: backgroundColor,
              image: backgroundImage != null
                  ? DecorationImage(
                      image: AssetImage(backgroundImage!),
                      fit: BoxFit.cover,
                      colorFilter: ColorFilter.mode(
                        backgroundColor.withAlpha(200),
                        BlendMode.dstATop,
                      ),
                    )
                  : null,
            ),
            child: Column(
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _getTitleText(
                      verticle: true,
                      fontSize: WanxType.largeTitle,
                      color: backgroundImage != null ? WanxSemantic.labelDark : null,
                    ),
                    const SizedBox(width: WanxSpace.lg),
                    _getAuthorText(
                      verticle: true,
                      textSize: WanxType.title1,
                      color: backgroundImage != null ? WanxSemantic.labelDark : null,
                    ),
                  ],
                ),
                Row(
                  children: [
                    const Spacer(),
                    _getAnxReaderLogo(
                      fontSize: WanxType.callout,
                      color: backgroundImage != null ? WanxSemantic.labelDark : null,
                    ),
                  ],
                ),
              ],
            )),
        Divider(
          color: textColor.withAlpha(40),
          height: 1,
        ),
        Padding(
          padding: const EdgeInsets.all(WanxSpace.xl),
          child: Column(children: [
            _getContent(),
            const SizedBox(height: WanxSpace.lg),
            _getChapterText(textSize: WanxType.title3),
          ]),
        ),
      ],
    );
  }

  Widget _buildModernTemplate() {
    return Container(
      decoration: BoxDecoration(
        image: backgroundImage != null
            ? DecorationImage(
                image: AssetImage(backgroundImage!),
                fit: BoxFit.cover,
                colorFilter: ColorFilter.mode(
                  backgroundColor.withAlpha(100),
                  BlendMode.dstATop,
                ),
              )
            : null,
      ),
      padding: const EdgeInsets.all(WanxSpace.xl),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          _getContent(verticle: true),
          const SizedBox(height: WanxSpace.xl),
          _getChapterText(verticle: true, leading: ''),
          Spacer(),
          Column(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            mainAxisSize: MainAxisSize.max,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.start,
                children: [
                  _getAuthorText(verticle: true),
                  const SizedBox(width: WanxSpace.lg),
                  _getTitleText(verticle: true),
                ],
              ),
              const SizedBox(height: WanxSpace.lg),
              _getAnxReaderLogo(),
            ],
          ),
        ],
      ),
    );
  }
}
