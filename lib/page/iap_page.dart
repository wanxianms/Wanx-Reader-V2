import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/iap_state.dart';
import 'package:anx_reader/service/iap/iap_service.dart';
import 'package:anx_reader/providers/iap.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:anx_reader/widgets/common/container/filled_container.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
// import 'package:flex_color_scheme/flex_color_scheme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

class IAPPage extends ConsumerWidget {
  const IAPPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final iapAsync = ref.watch(iapProvider);

    return iapAsync.when(
      loading: () => Scaffold(
        appBar: AppBar(
          title: Text(L10n.of(context).iapPageTitle),
        ),
        body: Semantics(
          liveRegion: true,
          label: L10n.of(context).iapPageTitle,
          child: const Center(child: CircularProgressIndicator()),
        ),
      ),
      error: (error, s) {
        AnxLog.severe('IAP: Error loading IAP state: $error', s);

        return Scaffold(
          appBar: AppBar(
            title: Text(L10n.of(context).iapPageTitle),
          ),
          body: WanxStateView(
            icon: Icons.error_outline,
            title: L10n.of(context).iapPageTitle,
            message: error.toString(),
            tone: WanxTone.danger,
          ),
        );
      },
      data: (iapState) => Scaffold(
        appBar: AppBar(
          title: Text(L10n.of(context).iapPageTitle),
          actions: [
            TextButton(
              onPressed: () => ref.read(iapProvider.notifier).restore(),
              style: TextButton.styleFrom(
                minimumSize: const Size(
                    kWanxMinTouchTarget, kWanxMinTouchTarget),
              ),
              child: Text(L10n.of(context).iapPageRestore),
            ),
          ],
        ),
        body: _buildContent(context, ref, iapState),
      ),
    );
  }

  Widget _buildContent(BuildContext context, WidgetRef ref, IapState state) {
    final notifier = ref.read(iapProvider.notifier);
    final List<Map<String, dynamic>> content = [
      {
        'icon': Icons.auto_awesome,
        'title': L10n.of(context).iapPageFeatureAi,
        'desc': L10n.of(context).iapPageFeatureAiDesc,
      },
      {
        'icon': Icons.sync,
        'title': L10n.of(context).iapPageFeatureSync,
        'desc': L10n.of(context).iapPageFeatureSyncDesc,
      },
      {
        'icon': Icons.bar_chart,
        'title': L10n.of(context).iapPageFeatureStats,
        'desc': L10n.of(context).iapPageFeatureStatsDesc,
      },
      {
        'icon': Icons.color_lens,
        'title': L10n.of(context).iapPageFeatureCustom,
        'desc': L10n.of(context).iapPageFeatureCustomDesc,
      },
      {
        'icon': Icons.note,
        'title': L10n.of(context).iapPageFeatureNote,
        'desc': L10n.of(context).iapPageFeatureNoteDesc,
      },
      {
        'icon': Icons.more_horiz,
        'title': L10n.of(context).iapPageFeatureRich,
        'desc': L10n.of(context).iapPageFeatureRichDesc,
      },
    ];

    final isBusy =
        state.isPurchasing || state.isRestoring || state.isRefreshing;
    final priceText =
        state.products.isNotEmpty ? state.products.first.price : '';

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: WanxSpace.xl20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _buildStatusCard(context, state),
                  const SizedBox(height: WanxSpace.xl20),
                  Text(
                    L10n.of(context).iapPageWhyChoose,
                    style: Theme.of(context).textTheme.displaySmall?.copyWith(
                          fontWeight: FontWeight.bold,
                        ),
                  ),
                  const SizedBox(height: WanxSpace.md),
                  LayoutBuilder(builder: (context, constraints) {
                    final columns = constraints.maxWidth >= 800
                        ? 3
                        : constraints.maxWidth >= 400
                            ? 2
                            : 1;
                    return Wrap(
                      children: content
                          .map((item) => SizedBox(
                                width: constraints.maxWidth / columns,
                                child: _buildFeatureItem(
                                  context,
                                  item['icon'],
                                  item['title'],
                                  item['desc'],
                                ),
                              ))
                          .toList(),
                    );
                  }),
                  const SizedBox(height: WanxSpace.xxl),
                  if (AnxPlatform.isMacOS || AnxPlatform.isIOS)
                    Text(L10n.of(context).iapPageRestoreHint),
                  if (AnxPlatform.isAndroid)
                    Text(L10n.of(context).iapPageRestoreHintPlayStore),
                  Wrap(
                    alignment: WrapAlignment.end,
                    children: [
                      TextButton(
                        child: Text(L10n.of(context).aboutPrivacyPolicy),
                        onPressed: () async {
                          launchUrl(
                            Uri.parse('https://github.com/wanxianms/Wanx-Reader-V2'),
                            mode: LaunchMode.externalApplication,
                          );
                        },
                      ),
                      TextButton(
                        child: Text(L10n.of(context).aboutTermsOfUse),
                        onPressed: () async {
                          launchUrl(
                            Uri.parse('https://github.com/wanxianms/Wanx-Reader-V2'),
                            mode: LaunchMode.externalApplication,
                          );
                        },
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (!state.isPurchased && state.isAvailable) ...[
                Padding(
                  padding: const EdgeInsets.all(WanxSpace.md),
                  child: Text(
                    L10n.of(context).iapPageLifetimeHint(
                        state.products.isEmpty ? '' : priceText),
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.bold,
                        ),
                  ),
                ),
                SafeArea(
                  bottom: state.errorMessage?.isEmpty ?? true,
                  minimum: (state.errorMessage?.isEmpty ?? true)
                      ? const EdgeInsets.only(bottom: WanxSpace.xl20)
                      : EdgeInsets.zero,
                  child: Semantics(
                    button: true,
                    label: L10n.of(context).iapPageOneTimePurchase,
                    child: FilledButton(
                      onPressed: isBusy ? null : notifier.buy,
                      style: FilledButton.styleFrom(
                        minimumSize:
                            const Size.fromHeight(kWanxMinTouchTarget),
                        padding: const EdgeInsets.symmetric(
                            vertical: WanxSpace.lg),
                      ),
                      child: isBusy
                          ? SizedBox(
                              width: WanxIconSize.md,
                              height: WanxIconSize.md,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color:
                                    Theme.of(context).colorScheme.onPrimary,
                              ),
                            )
                          : Text(L10n.of(context).iapPageOneTimePurchase),
                    ),
                  ),
                ),
              ],
              if (state.errorMessage != null && state.errorMessage!.isNotEmpty)
                SafeArea(
                  minimum: const EdgeInsets.only(bottom: WanxSpace.xl20),
                  child: Padding(
                    padding: const EdgeInsets.only(top: WanxSpace.xl20),
                    child: Text(
                      state.errorMessage!,
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                            color: Theme.of(context).colorScheme.error,
                          ),
                      textAlign: TextAlign.center,
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildStatusCard(BuildContext context, IapState state) {
    WanxTone tone;
    IconData statusIcon;
    String statusDescription;
    String? timeInfo;

    switch (state.status) {
      case IAPStatus.purchased:
        statusIcon = Icons.verified;
        statusDescription = L10n.of(context).iapPageStatusPurchased;
        tone = WanxTone.success;
        if (state.purchaseDate != null) {
          timeInfo = L10n.of(context).iapPageDatePurchased(
            _formatDate(state.purchaseDate!),
          );
        }
        break;
      case IAPStatus.trial:
        statusIcon = Icons.access_time;
        statusDescription =
            L10n.of(context).iapPageStatusTrial(state.trialDaysLeft.toString());
        tone = WanxTone.info;
        if (state.trialStartDate != null &&
            state.trialStartDate!.millisecondsSinceEpoch > 0) {
          timeInfo = L10n.of(context).iapPageDateTrialStart(
            _formatDate(state.trialStartDate!),
          );
        }
        break;
      case IAPStatus.trialExpired:
        statusIcon = Icons.timer_off;
        statusDescription = L10n.of(context).iapPageStatusTrialExpired;
        tone = WanxTone.warning;
        if (state.trialStartDate != null &&
            state.trialStartDate!.millisecondsSinceEpoch > 0) {
          timeInfo = L10n.of(context).iapPageDateTrialStart(
            _formatDate(state.trialStartDate!),
          );
        }
        break;
      case IAPStatus.originalUser:
        statusIcon = Icons.stars;
        statusDescription = L10n.of(context).iapPageStatusOriginal;
        tone = WanxTone.primary;
        if (state.trialStartDate != null &&
            state.trialStartDate!.millisecondsSinceEpoch > 0) {
          timeInfo = L10n.of(context).iapPageDateOriginal(
            _formatDate(state.trialStartDate!),
          );
        }
        break;
      case IAPStatus.unknown:
        statusIcon = Icons.help_outline;
        statusDescription = L10n.of(context).iapPageStatusUnknown;
        tone = WanxTone.neutral;
        break;
    }

    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      container: true,
      label: '${state.status.title(context)}，$statusDescription',
      child: FilledContainer(
        color: tone.background(scheme),
        child: Padding(
        padding: const EdgeInsets.all(WanxSpace.lg),
        child: Column(
          children: [
            Icon(
              statusIcon,
              size: WanxIconSize.illustration,
              color: tone.foreground(scheme),
            ),
            const SizedBox(height: WanxSpace.md),
            Text(
              state.status.title(context),
              style: Theme.of(context).textTheme.displaySmall?.copyWith(
                    fontWeight: FontWeight.bold,
                    color: tone.foreground(scheme),
                  ),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: WanxSpace.xs),
            Text(
              statusDescription,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: tone.foreground(scheme),
                  ),
              textAlign: TextAlign.center,
            ),
            if (timeInfo != null) ...[
              const SizedBox(height: WanxSpace.xs),
              Text(
                timeInfo,
                style: Theme.of(context).textTheme.titleSmall?.copyWith(
                      color: tone.foreground(scheme),
                    ),
                textAlign: TextAlign.center,
              ),
            ],
            if (state.status == IAPStatus.trial)
              Padding(
                padding: const EdgeInsets.only(top: WanxSpace.sm),
                child: WanxProgressBar(
                  value: state.trialDaysLeft / IAPService.kTrialDays,
                  semanticLabel: statusDescription,
                  tone: tone,
                ),
              ),
          ],
          ),
        ),
      ),
    );
  }

  String _formatDate(DateTime date) {
    return date.toIso8601String().substring(0, 10);
  }

  Widget _buildFeatureItem(
      BuildContext context, IconData icon, String title, String description) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: WanxSpace.sm),
      child: Row(
        children: [
          Icon(icon,
              size: WanxIconSize.xl,
              color: Theme.of(context).colorScheme.primary),
          const SizedBox(width: WanxSpace.lg),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                Text(
                  description,
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color:
                            Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
