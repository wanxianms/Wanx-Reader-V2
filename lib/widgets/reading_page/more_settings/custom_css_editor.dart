import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/reading_page.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:flutter/material.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';

class CustomCSSEditor extends StatefulWidget {
  const CustomCSSEditor({super.key});

  @override
  State<CustomCSSEditor> createState() => _CustomCSSEditorState();
}

class _CustomCSSEditorState extends State<CustomCSSEditor> {
  late TextEditingController _cssController;
  bool _hasValidationErrors = false;
  String _validationMessage = '';
  bool _isExpanded = false;
  String _tempCSS = '';

  static const String defaultCSS = '''p {
  color:red !important;
}
''';

  @override
  void initState() {
    super.initState();
    final currentCSS = Prefs().customCSS;
    _tempCSS = currentCSS.isEmpty ? defaultCSS : currentCSS;
    _cssController = TextEditingController(text: _tempCSS);
    _cssController.addListener(_onCSSChanged);
    _isExpanded = Prefs().customCSSEnabled;
  }

  @override
  void dispose() {
    _cssController.removeListener(_onCSSChanged);
    _cssController.dispose();
    super.dispose();
  }

  void _onCSSChanged() {
    _tempCSS = _cssController.text;
    _validateCSS(_tempCSS);
  }

  void _validateCSS(String css) {
    setState(() {
      _hasValidationErrors = false;
      _validationMessage = '';
    });

    if (css.trim().isEmpty) return;

    final lines = css.split('\n');
    for (int i = 0; i < lines.length; i++) {
      final line = lines[i].trim();
      if (line.isEmpty ||
          line.startsWith('/*') ||
          line.startsWith('*') ||
          line.startsWith('*/')) {
        continue;
      }

      final openBraces = '{'.allMatches(css).length;
      final closeBraces = '}'.allMatches(css).length;
      if (openBraces != closeBraces) {
        setState(() {
          _hasValidationErrors = true;
          _validationMessage = L10n.of(context).cssValidationUnmatchedBraces;
        });
        return;
      }

      if (line.contains(':') && !line.contains('{') && !line.contains('}')) {
        if (!line.endsWith(';') && !line.endsWith('{')) {
          setState(() {
            _hasValidationErrors = true;
            _validationMessage =
                L10n.of(context).cssValidationMissingSemicolon(i + 1);
          });
          return;
        }
      }
    }
  }

  void _applyCSS() {
    epubPlayerKey.currentState?.changeStyle(null);
  }

  void _saveAndApply() {
    if (_hasValidationErrors) return;

    Prefs().customCSS = _tempCSS;

    if (Prefs().customCSSEnabled) {
      _applyCSS();
    }

    AnxToast.show(L10n.of(context).commonSaved);
  }

  void _restoreDefault() {
    _cssController.text = defaultCSS;
    _tempCSS = defaultCSS;
    _validateCSS(defaultCSS);
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(child: Text(L10n.of(context).customCssEnabled)),
            Semantics(
              label: L10n.of(context).customCssEnabled,
              child: Switch(
              value: Prefs().customCSSEnabled,
              onChanged: (value) {
                setState(() {
                  Prefs().customCSSEnabled = value;
                  _isExpanded = value;
                  if (!_hasValidationErrors) {
                    _applyCSS();
                  }
                });
              },
              ),
            ),
          ],
        ),
        if (_isExpanded) ...[
          const SizedBox(height: WanxSpace.lg),
          if (_hasValidationErrors)
            Semantics(
              liveRegion: true,
              container: true,
              child: Container(
                margin: const EdgeInsets.only(bottom: WanxSpace.sm),
                padding: const EdgeInsets.all(WanxSpace.sm),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.errorContainer,
                  borderRadius: BorderRadius.circular(WanxRadius.sm),
                  border: Border.all(
                      color: Theme.of(context).colorScheme.error, width: 1),
                ),
                child: Row(
                  children: [
                    Icon(Icons.error_outline,
                        color:
                            Theme.of(context).colorScheme.onErrorContainer,
                        size: WanxSpace.lg),
                    const SizedBox(width: WanxSpace.sm),
                    Expanded(
                      child: Text(
                        _validationMessage,
                        style: TextStyle(
                            color: Theme.of(context)
                                .colorScheme
                                .onErrorContainer,
                            fontSize: WanxType.caption1),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          Container(
            height: 200,
            decoration: BoxDecoration(
              border: Border.all(
                  color: Theme.of(context).colorScheme.outlineVariant),
              borderRadius: BorderRadius.circular(WanxRadius.sm),
            ),
            child: Semantics(
              textField: true,
              label: L10n.of(context).cssEditorHint,
              child: TextField(
              controller: _cssController,
              maxLines: null,
              expands: true,
              style: const TextStyle(
                fontFamily: 'Courier New',
                fontSize: WanxType.subhead,
                height: 1.4,
              ),
              decoration: InputDecoration(
                hintText: L10n.of(context).cssEditorHint,
                border: InputBorder.none,
                contentPadding: const EdgeInsets.all(WanxSpace.md),
              ),
              textAlignVertical: TextAlignVertical.top,
              ),
            ),
          ),
          const SizedBox(height: WanxSpace.md),
          Wrap(
            alignment: WrapAlignment.end,
            spacing: WanxSpace.md,
            runSpacing: WanxSpace.sm,
            children: [
              TextButton.icon(
                onPressed: _restoreDefault,
                icon: const Icon(Icons.restore, size: WanxSpace.lg),
                label: Text(L10n.of(context).cssRestoreDefault),
              ),
              ElevatedButton.icon(
                onPressed: _hasValidationErrors ? null : _saveAndApply,
                icon: const Icon(Icons.save, size: WanxSpace.lg),
                label: Text(L10n.of(context).cssSaveAndApply),
                style: ElevatedButton.styleFrom(
                  padding:
                      const EdgeInsets.symmetric(horizontal: WanxSpace.lg, vertical: WanxSpace.sm),
                ),
              ),
            ],
          ),
          const SizedBox(height: WanxSpace.sm),
        ],
      ],
    );
  }
}
