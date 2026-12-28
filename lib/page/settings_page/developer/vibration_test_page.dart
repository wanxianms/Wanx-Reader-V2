import 'package:anx_reader/service/vibration_service.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:flutter/material.dart';

class VibrationTestPage extends StatefulWidget {
  const VibrationTestPage({super.key});

  @override
  State<VibrationTestPage> createState() => _VibrationTestPageState();
}

class _VibrationTestPageState extends State<VibrationTestPage> {
  VibrationCapabilities? _capabilities;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _loadCapabilities();
  }

  Future<void> _loadCapabilities() async {
    final caps = await VibrationService.getCapabilities();
    if (!mounted) return;
    setState(() {
      _capabilities = caps;
      _loading = false;
    });
  }

  Future<void> _trigger(VibrationType type) async {
    await VibrationService.vibrate(type);
  }

  @override
  Widget build(BuildContext context) {
    final caps = _capabilities;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Vibration Test'),
        actions: [
          IconButton(
            onPressed: _loadCapabilities,
            icon: const Icon(Icons.refresh),
            tooltip: 'Refresh capabilities',
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(WanxSpace.lg),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(WanxSpace.lg),
              child: _loading || caps == null
                  ? const WanxStateView(
                      icon: Icons.hourglass_top_outlined,
                      title: '正在检测振动能力…',
                      compact: true,
                    )
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          'Capabilities',
                          style: TextStyle(
                            fontSize: WanxType.headline,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        const SizedBox(height: WanxSpace.md),
                        _buildCapabilityRow('Has Vibrator', caps.hasVibrator),
                        _buildCapabilityRow(
                            'Has Amplitude Control', caps.hasAmplitudeControl),
                        _buildCapabilityRow('Supports Custom Patterns',
                            caps.hasCustomVibrationsSupport),
                        _buildCapabilityRow(
                            'Can Use Haptics', caps.canUseHaptics),
                        _buildCapabilityRow(
                            'Has Any Feedback', caps.hasAnyVibration),
                      ],
                    ),
            ),
          ),
          const SizedBox(height: WanxSpace.xl),
          const Text(
            'Vibration Types',
            style: TextStyle(
              fontSize: WanxType.headline,
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: WanxSpace.md),
          Wrap(
            spacing: WanxSpace.sm,
            runSpacing: WanxSpace.sm,
            children: VibrationType.values.map(
              (type) {
                return OutlinedButton(
                  onPressed: (caps?.hasAnyVibration ?? false)
                      ? () => _trigger(type)
                      : null,
                  child: Text(_labelForType(type)),
                );
              },
            ).toList(),
          ),
        ],
      ),
    );
  }

  Widget _buildCapabilityRow(String label, bool supported) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: WanxSpace.xs),
      child: Row(
        children: [
          Icon(
            supported ? Icons.check_circle : Icons.cancel,
            color: supported
                ? Theme.of(context).colorScheme.primary
                : Theme.of(context).colorScheme.error,
            size: WanxIconSize.md,
          ),
          const SizedBox(width: WanxSpace.sm),
          Expanded(child: Text(label)),
          Text(supported ? '支持' : '不支持'),
        ],
      ),
    );
  }

  String _labelForType(VibrationType type) {
    final buffer = StringBuffer();
    final name = type.name;

    for (int i = 0; i < name.length; i++) {
      final char = name[i];
      final isUpper = char.toUpperCase() == char && char.toLowerCase() != char;
      if (i == 0) {
        buffer.write(char.toUpperCase());
        continue;
      }
      if (isUpper) {
        buffer.write(' ');
        buffer.write(char);
      } else {
        buffer.write(char);
      }
    }

    return buffer.toString();
  }
}
