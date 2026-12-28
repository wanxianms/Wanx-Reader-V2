import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/config/config_item.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

/// Generic service configuration form widget.
/// Renders form fields based on ConfigItem definitions.
class ServiceConfigForm extends StatefulWidget {
  final List<ConfigItem> configItems;
  final Map<String, dynamic> initialConfig;
  final Function(Map<String, dynamic>) onConfigChanged;

  const ServiceConfigForm({
    super.key,
    required this.configItems,
    required this.initialConfig,
    required this.onConfigChanged,
  });

  @override
  State<ServiceConfigForm> createState() => _ServiceConfigFormState();
}

class _ServiceConfigFormState extends State<ServiceConfigForm> {
  late Map<String, dynamic> _currentConfig;
  // Track password visibility for each password field
  final Map<String, bool> _passwordVisibility = {};

  @override
  void initState() {
    super.initState();
    _currentConfig = Map.from(widget.initialConfig);
  }

  @override
  void didUpdateWidget(ServiceConfigForm oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialConfig != widget.initialConfig) {
      setState(() {
        _currentConfig = Map.from(widget.initialConfig);
      });
    }
  }

  void _updateConfig(String key, dynamic value) {
    setState(() {
      _currentConfig[key] = value;
    });
    widget.onConfigChanged(_currentConfig);
  }

  void _togglePasswordVisibility(String key) {
    setState(() {
      _passwordVisibility[key] = !(_passwordVisibility[key] ?? false);
    });
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: widget.configItems.map((item) {
        return Padding(
          padding: const EdgeInsets.only(bottom: WanxSpace.md),
          child: _buildConfigItem(item),
        );
      }).toList(),
    );
  }

  Widget _buildConfigItem(ConfigItem item) {
    switch (item.type) {
      case ConfigItemType.text:
        return TextField(
          decoration: InputDecoration(
            labelText: item.label,
            helperText: item.description,
            border: const OutlineInputBorder(),
          ),
          controller: TextEditingController(
            text: _currentConfig[item.key]?.toString() ??
                item.defaultValue?.toString() ??
                '',
          )..selection = TextSelection.collapsed(
              offset: _currentConfig[item.key]?.toString().length ?? 0),
          onChanged: (value) => _updateConfig(item.key, value),
        );

      case ConfigItemType.password:
        final isVisible = _passwordVisibility[item.key] ?? false;
        return TextField(
          obscureText: !isVisible,
          decoration: InputDecoration(
            labelText: item.label,
            helperText: item.description,
            border: const OutlineInputBorder(),
            suffixIcon: IconButton(
              tooltip: isVisible ? '隐藏密码' : '显示密码',
              icon: Icon(
                isVisible ? Icons.visibility_off : Icons.visibility,
              ),
              onPressed: () => _togglePasswordVisibility(item.key),
            ),
          ),
          controller: TextEditingController(
            text: _currentConfig[item.key]?.toString() ??
                item.defaultValue?.toString() ??
                '',
          )..selection = TextSelection.collapsed(
              offset: _currentConfig[item.key]?.toString().length ?? 0),
          onChanged: (value) => _updateConfig(item.key, value),
        );

      case ConfigItemType.number:
        return TextField(
          decoration: InputDecoration(
            labelText: item.label,
            helperText: item.description,
            border: const OutlineInputBorder(),
          ),
          keyboardType: TextInputType.number,
          controller: TextEditingController(
            text: _currentConfig[item.key]?.toString() ??
                item.defaultValue?.toString() ??
                '',
          )..selection = TextSelection.collapsed(
              offset: _currentConfig[item.key]?.toString().length ?? 0),
          onChanged: (value) =>
              _updateConfig(item.key, int.tryParse(value) ?? 0),
        );

      case ConfigItemType.range:
        final double min = item.min ?? 0.0;
        final double max = item.max ?? 100.0;
        final double step = item.step ?? 1.0;
        final double currentValue =
            (_currentConfig[item.key] ?? item.defaultValue ?? min).toDouble();
        final String unit = item.unit ?? '';

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: WanxSpace.lg),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: Text(
                      item.label,
                      style: const TextStyle(fontSize: WanxType.callout),
                    ),
                  ),
                  Text(
                    '${currentValue.round()}$unit',
                    style: TextStyle(
                      fontSize: WanxType.callout,
                      fontWeight: FontWeight.bold,
                      color: Theme.of(context).colorScheme.primary,
                    ),
                  ),
                ],
              ),
            ),
            if (item.description != null)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: WanxSpace.lg),
                child: Text(
                  item.description!,
                  style: TextStyle(
                    fontSize: WanxType.caption1,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            Slider(
              value: currentValue.clamp(min, max),
              min: min,
              max: max,
              divisions: ((max - min) / step).round(),
              label: '${currentValue.round()}$unit',
              onChanged: (value) {
                _updateConfig(item.key, value.round());
              },
            ),
          ],
        );

      case ConfigItemType.toggle:
        return SwitchListTile(
          title: Text(item.label),
          subtitle: item.description != null ? Text(item.description!) : null,
          value: _currentConfig[item.key] ?? item.defaultValue ?? false,
          onChanged: (value) => _updateConfig(item.key, value),
        );

      case ConfigItemType.select:
        if (item.options == null || item.options!.isEmpty) {
          return const WanxStateView(
          icon: Icons.list_alt_outlined,
          title: '暂无可选项',
          compact: true,
        );
        }

        final String currentValue = _currentConfig[item.key]?.toString() ??
            item.defaultValue?.toString() ??
            item.options!.first['value']?.toString() ??
            '';

        return DropdownButtonFormField<String>(
          decoration: InputDecoration(
            labelText: item.label,
            helperText: item.description,
            border: const OutlineInputBorder(),
          ),
          value: currentValue,
          isExpanded: true,
          items: item.options!.map((option) {
            return DropdownMenuItem<String>(
              value: option['value'].toString(),
              child: Text(option['label'].toString(),
                  maxLines: 1, overflow: TextOverflow.ellipsis),
            );
          }).toList(),
          onChanged: (value) {
            if (value != null) {
              _updateConfig(item.key, value);
            }
          },
        );

      case ConfigItemType.radio:
        if (item.options == null || item.options!.isEmpty) {
          return const WanxStateView(
          icon: Icons.list_alt_outlined,
          title: '暂无可选项',
          compact: true,
        );
        }

        final currentValue = _currentConfig[item.key] ?? item.defaultValue;

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(bottom: WanxSpace.sm),
              child: Text(
                item.label,
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
            ),
            if (item.description != null)
              Padding(
                padding: const EdgeInsets.only(bottom: WanxSpace.sm),
                child: Text(item.description!),
              ),
            ...item.options!.map((option) {
              return RadioListTile<dynamic>(
                title: Text(option['label'].toString()),
                value: option['value'],
                groupValue: currentValue,
                onChanged: (value) => _updateConfig(item.key, value),
              );
            }),
          ],
        );

      case ConfigItemType.checkbox:
        return CheckboxListTile(
          title: Text(item.label),
          subtitle: item.description != null ? Text(item.description!) : null,
          value: _currentConfig[item.key] ?? item.defaultValue ?? false,
          onChanged: (value) {
            if (value != null) {
              _updateConfig(item.key, value);
            }
          },
        );

      case ConfigItemType.tip:
        return Padding(
          padding: const EdgeInsets.only(bottom: WanxSpace.sm),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Icon(Icons.info_outline, size: WanxIconSize.md),
                  const SizedBox(width: WanxSpace.sm),
                  Expanded(
                    child: Text(
                      item.defaultValue?.toString() ?? '',
                      style: const TextStyle(fontSize: WanxType.subhead),
                    ),
                  ),
                ],
              ),
              if (item.link != null)
                Padding(
                  padding: const EdgeInsets.only(left: WanxSpace.xl + WanxSpace.xs, top: WanxSpace.xs),
                  child: TextButton(
                    onPressed: () => launchUrl(
                      Uri.parse(item.link!),
                      mode: LaunchMode.externalApplication,
                    ),
                    child: Text(
                      L10n.of(context).settingsNarrateClickForHelp,
                      style: TextStyle(
                        color: WanxSemantic.accentText(
                            Theme.of(context).brightness),
                        decoration: TextDecoration.underline,
                        fontSize: WanxType.subhead,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
    }
  }
}
