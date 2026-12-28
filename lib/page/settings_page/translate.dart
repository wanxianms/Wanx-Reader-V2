import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/lang_list.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/translate/index.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/widgets/common/container/filled_container.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:anx_reader/widgets/settings/service_config_form.dart';
import 'package:anx_reader/widgets/settings/settings_section.dart';
import 'package:anx_reader/widgets/settings/settings_tile.dart';
import 'package:anx_reader/widgets/settings/settings_title.dart';
import 'package:flutter/material.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';

class TranslateSetting extends StatefulWidget {
  const TranslateSetting({super.key});

  @override
  State<TranslateSetting> createState() => _TranslateSettingState();
}

class _TranslateSettingState extends State<TranslateSetting> {
  Widget autoTranslateSelection() {
    return SwitchListTile(
      contentPadding: EdgeInsets.zero,
      value: Prefs().autoTranslateSelection,
      onChanged: (bool value) => setState(() {
        Prefs().autoTranslateSelection = value;
      }),
      title: Text(L10n.of(context).readingPageAutoTranslateSelection),
    );
  }

  @override
  Widget build(BuildContext context) {
    return settingsSections(
      sections: [
        SettingsSection(
          title: Text(L10n.of(context).underlineTranslation),
          tiles: [
            CustomSettingsTile(
              child: FilledContainer(
                margin: const EdgeInsets.all(WanxSpace.xs),
                color: Theme.of(context).colorScheme.surfaceContainer,
                radius: WanxRadius.sheet,
                child: Padding(
                  padding: EdgeInsets.all(WanxSpace.sm),
                  child: Column(
                    children: [
                      TranslationConfig(
                        setState: () => setState(() {}),
                      ),
                      Row(
                        children: [
                          Icon(Icons.info_outline, color: WanxTone.info.foreground(Theme.of(context).colorScheme)),
                          SizedBox(width: WanxSpace.sm),
                          Expanded(
                            child: Text(
                              L10n.of(context).underlineTranslationTip,
                              style: TextStyle(
                                fontSize: WanxType.caption1,
                                color: Theme.of(context).colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
            CustomSettingsTile(
              child: Padding(
                padding: const EdgeInsets.all(WanxSpace.sm),
                child: autoTranslateSelection(),
              ),
            ),
          ],
        ),
        SettingsSection(
          title: Text(L10n.of(context).fullTextTranslation),
          tiles: [
            CustomSettingsTile(
              child: FilledContainer(
                margin: const EdgeInsets.all(WanxSpace.xs),
                color: Theme.of(context).colorScheme.surfaceContainer,
                radius: WanxRadius.sheet,
                child: Padding(
                  padding: EdgeInsets.all(WanxSpace.sm),
                  child: Column(
                    children: [
                      FullTextTranslationConfig(
                        setState: () => setState(() {}),
                      ),
                      Row(
                        children: [
                          Icon(Icons.info_outline, color: WanxTone.warning.foreground(Theme.of(context).colorScheme)),
                          SizedBox(width: WanxSpace.sm),
                          Expanded(
                            child: Text(
                              L10n.of(context).fullTextTranslationTip,
                              style: TextStyle(
                                fontSize: WanxType.caption1,
                                color: Theme.of(context).colorScheme.onSurfaceVariant,
                              ),
                            ),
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
        SettingsSection(
          title: Text(L10n.of(context).translationServiceConfiguration),
          tiles: [
            for (var service in TranslateService.activeValues)
              CustomSettingsTile(
                child: TranslateSettingItem(service: service),
              ),
          ],
        ),
      ],
    );
  }
}

class TranslationConfig extends StatelessWidget {
  const TranslationConfig({super.key, required this.setState});

  final VoidCallback setState;

  static const currentServiceTextStyle = TextStyle(
    fontSize: WanxType.headline,
    fontWeight: FontWeight.bold,
  );

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Column(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            TextButton(
              onPressed: () {
                showModalBottomSheet(
                  context: context,
                  builder: (context) => const TranslateServicePicker(),
                ).then((value) {
                  setState();
                });
              },
              child: Text(
                Prefs().translateService.getLabel(context),
                style: currentServiceTextStyle,
              ),
            ),
            Text(L10n.of(context).settingsTranslateCurrentService),
          ],
        ),
        const Divider(),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Expanded(
              child: TextButton(
                onPressed: () {
                  showModalBottomSheet(
                    context: context,
                    builder: (context) => const TranslateLangPicker(
                        isFrom: true, isWebView: false),
                  ).then((value) {
                    setState();
                  });
                },
                child: Text(Prefs().translateFrom.getNative(context)),
              ),
            ),
            const Icon(Icons.arrow_forward_ios),
            Expanded(
              child: TextButton(
                onPressed: () {
                  showModalBottomSheet(
                    context: context,
                    builder: (context) => const TranslateLangPicker(
                        isFrom: false, isWebView: false),
                  ).then((value) {
                    setState();
                  });
                },
                child: Text(
                  Prefs().translateTo.getNative(context),
                  textAlign: TextAlign.center,
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

class FullTextTranslationConfig extends StatelessWidget {
  const FullTextTranslationConfig({super.key, required this.setState});

  final VoidCallback setState;

  static const currentServiceTextStyle = TextStyle(
    fontSize: WanxType.headline,
    fontWeight: FontWeight.bold,
  );

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Column(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            TextButton(
              onPressed: () {
                showModalBottomSheet(
                  context: context,
                  builder: (context) => const FullTextTranslateServicePicker(),
                ).then((value) {
                  setState();
                });
              },
              child: Text(
                Prefs().fullTextTranslateService.getLabel(context),
                style: currentServiceTextStyle,
              ),
            ),
            Text(L10n.of(context).settingsTranslateCurrentService),
          ],
        ),
        const Divider(),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Expanded(
              child: TextButton(
                onPressed: () {
                  showModalBottomSheet(
                    context: context,
                    builder: (context) => const TranslateLangPicker(
                        isFrom: true, isWebView: true),
                  ).then((value) {
                    setState();
                  });
                },
                child: Text(Prefs().fullTextTranslateFrom.getNative(context)),
              ),
            ),
            const Icon(Icons.arrow_forward_ios),
            Expanded(
              child: TextButton(
                onPressed: () {
                  showModalBottomSheet(
                    context: context,
                    builder: (context) => const TranslateLangPicker(
                        isFrom: false, isWebView: true),
                  ).then((value) {
                    setState();
                  });
                },
                child: Text(
                  Prefs().fullTextTranslateTo.getNative(context),
                  textAlign: TextAlign.center,
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

class TranslateServicePicker extends StatelessWidget {
  const TranslateServicePicker({super.key});

  @override
  Widget build(BuildContext context) {
    return ListView.builder(
      itemCount: TranslateService.activeValues.length,
      itemBuilder: (context, index) {
        final service = TranslateService.activeValues.elementAt(index);
        final selected = Prefs().translateService == service;
        return ListTile(
          selected: selected,
          title: Text(service.getLabel(context)),
          trailing: selected
              ? Icon(Icons.check,
                  color: Theme.of(context).colorScheme.primary)
              : null,
          onTap: () {
            Prefs().translateService = service;
            Navigator.pop(context);
          },
        );
      },
    );
  }
}

class FullTextTranslateServicePicker extends StatelessWidget {
  const FullTextTranslateServicePicker({super.key});

  @override
  Widget build(BuildContext context) {
    final services =
        TranslateService.activeValues.where((s) => !s.isWebView).toList();

    return ListView.builder(
      itemCount: services.length,
      itemBuilder: (context, index) => ListTile(
        selected: Prefs().fullTextTranslateService == services[index],
        title: Text(services[index].getLabel(context)),
        trailing: Prefs().fullTextTranslateService == services[index]
            ? Icon(Icons.check,
                color: Theme.of(context).colorScheme.primary)
            : null,
        onTap: () {
          Prefs().fullTextTranslateService = services[index];
          Navigator.pop(context);
        },
      ),
    );
  }
}

class TranslateLangPicker extends StatelessWidget {
  const TranslateLangPicker(
      {super.key, required this.isFrom, this.isWebView = false});

  final bool isFrom;
  final bool isWebView;

  @override
  Widget build(BuildContext context) {
    return ListView.builder(
      itemCount: LangListEnum.values.length,
      itemBuilder: (context, index) {
        final current = isWebView
            ? (isFrom
                ? Prefs().fullTextTranslateFrom
                : Prefs().fullTextTranslateTo)
            : (isFrom ? Prefs().translateFrom : Prefs().translateTo);
        final selected = current == LangListEnum.values[index];
        return ListTile(
        selected: selected,
        trailing: selected
            ? Icon(Icons.check,
                color: Theme.of(context).colorScheme.primary)
            : null,
        title: Text(LangListEnum.values[index].getNative(context)),
        subtitle: Text(LangListEnum.values[index].name[0].toUpperCase() +
            LangListEnum.values[index].name.substring(1)),
        onTap: () {
          if (isWebView) {
            if (isFrom) {
              Prefs().fullTextTranslateFrom = LangListEnum.values[index];
            } else {
              Prefs().fullTextTranslateTo = LangListEnum.values[index];
            }
          } else {
            if (isFrom) {
              Prefs().translateFrom = LangListEnum.values[index];
            } else {
              Prefs().translateTo = LangListEnum.values[index];
            }
          }
          Navigator.pop(context);
        },
        );
      },
    );
  }
}

class TranslateSettingItem extends StatefulWidget {
  const TranslateSettingItem({super.key, required this.service});

  final TranslateService service;

  @override
  State<TranslateSettingItem> createState() => _TranslateSettingItemState();
}

class _TranslateSettingItemState extends State<TranslateSettingItem> {
  bool isExpanded = false;
  static const testText = "Hello, world!";
  static const languageTextStyle = TextStyle(
    fontSize: WanxType.callout,
    fontWeight: FontWeight.bold,
  );

  Map<String, dynamic> _currentConfig = {};

  @override
  void initState() {
    super.initState();
    _loadConfig();
  }

  void _loadConfig() {
    _currentConfig = getTranslateServiceConfig(widget.service);
    setState(() {});
  }

  Widget languageText(String text) {
    return Expanded(
      child: Text(
        text,
        style: languageTextStyle,
        textAlign: TextAlign.center,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
    );
  }

  void _saveConfig() {
    try {
      saveTranslateServiceConfig(widget.service, _currentConfig);
      AnxToast.show(L10n.of(context).commonSaved);
    } catch (e) {
      AnxToast.show(L10n.of(context).commonFailed);
    }
  }

  @override
  Widget build(BuildContext context) {
    final configItems = getTranslateServiceConfigItems(context, widget.service);

    return Card(
      margin: const EdgeInsets.all(WanxSpace.md),
      color: isExpanded
          ? Theme.of(context).colorScheme.secondaryContainer
          : Theme.of(context).colorScheme.surface.withValues(alpha: 0),
      shadowColor: Theme.of(context).colorScheme.surface.withValues(alpha: 0),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            leading: const Icon(Icons.translate_outlined),
            title: Text(widget.service.getLabel(context)),
            onTap: () {
              setState(() {
                isExpanded = !isExpanded;
              });
            },
          ),
          AnimatedSize(
            duration: MediaQuery.disableAnimationsOf(context)
                ? Duration.zero
                : const Duration(milliseconds: 200),
            curve: Curves.easeInOut,
            alignment: Alignment.topCenter,
            child: isExpanded
                ? Padding(
                    padding: const EdgeInsets.all(WanxSpace.lg),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        ServiceConfigForm(
                          configItems: configItems,
                          initialConfig: _currentConfig,
                          onConfigChanged: (newConfig) {
                            _currentConfig = newConfig;
                          },
                        ),
                        const Divider(),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.end,
                          children: [
                            TextButton(
                              onPressed: () {
                                _saveConfig();
                                SmartDialog.show(
                                  useSystem: true,
                                  animationType:
                                      SmartAnimationType.centerFade_otherSlide,
                                  builder: (context) => AlertDialog(
                                    title: const Center(
                                      child: Icon(Icons.check_circle),
                                    ),
                                    content: SingleChildScrollView(
                                      child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Row(
                                          mainAxisAlignment:
                                              MainAxisAlignment.center,
                                          children: [
                                            languageText(
                                              Prefs()
                                                  .translateFrom
                                                  .getNative(context),
                                            ),
                                            const Icon(Icons.arrow_forward_ios),
                                            languageText(
                                              Prefs()
                                                  .translateTo
                                                  .getNative(context),
                                            ),
                                          ],
                                        ),
                                        const Divider(),
                                        const Text(testText),
                                        const Icon(Icons.arrow_downward),
                                        translateText(testText,
                                            service: widget.service),
                                      ],
                                      ),
                                    ),
                                    actions: [
                                      TextButton(
                                        onPressed: () =>
                                            Navigator.of(context).pop(),
                                        child:
                                            Text(L10n.of(context).commonOk),
                                      ),
                                    ],
                                  ),
                                );
                              },
                              child: Text(L10n.of(context).commonTest),
                            ),
                            TextButton(
                              onPressed: () {
                                _saveConfig();
                                setState(() {
                                  isExpanded = !isExpanded;
                                });
                              },
                              child: Text(L10n.of(context).commonSave),
                            ),
                          ],
                        ),
                      ],
                    ),
                  )
                : const SizedBox.shrink(),
          ),
        ],
      ),
    );
  }
}
