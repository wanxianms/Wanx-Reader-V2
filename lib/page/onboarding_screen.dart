import 'package:anx_reader/page/settings_page/appearance.dart';
import 'package:flutter/material.dart';
import 'package:introduction_screen/introduction_screen.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:provider/provider.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';

/// Onboarding screen for first-time users
/// Shows introduction pages covering key features and settings
class OnboardingScreen extends StatefulWidget {
  final VoidCallback onComplete;

  const OnboardingScreen({
    super.key,
    required this.onComplete,
  });

  @override
  State<OnboardingScreen> createState() => _OnboardingScreenState();
}

class _OnboardingScreenState extends State<OnboardingScreen> {
  final GlobalKey<IntroductionScreenState> _introKey =
      GlobalKey<IntroductionScreenState>();

  @override
  Widget build(BuildContext context) {
    return IntroductionScreen(
      key: _introKey,
      globalBackgroundColor: Theme.of(context).scaffoldBackgroundColor,
      allowImplicitScrolling: true,
      infiniteAutoScroll: false,
      globalHeader: Align(
        alignment: Alignment.topRight,
        child: SafeArea(
          child: Padding(
            padding: const EdgeInsets.only(top: WanxSpace.lg, right: WanxSpace.lg),
            child: _buildSkipButton(),
          ),
        ),
      ),
      pages: [
        _buildWelcomePage(),
        _buildAppearancePage(),
        _buildSyncPage(),
        _buildAIPage(),
        _buildCompletePage(),
      ],
      onDone: _onIntroEnd,
      onSkip: _onIntroEnd,
      showSkipButton: false, // We handle skip in globalHeader
      showBackButton: true,
      showNextButton: true,
      skipOrBackFlex: 0,
      nextFlex: 0,
      showBottomPart: true,
      curve: Curves.fastLinearToSlowEaseIn,
      controlsMargin: const EdgeInsets.all(WanxSpace.lg),
      controlsPadding:
          const EdgeInsets.symmetric(horizontal: WanxSpace.sm, vertical: WanxSpace.xs),
      dotsDecorator: DotsDecorator(
        size: const Size(WanxSpace.md, WanxSpace.md),
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        activeSize: const Size(WanxSpace.xl, WanxSpace.md),
        activeColor: WanxSemantic.accentText(Theme.of(context).brightness),
        activeShape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.all(Radius.circular(WanxRadius.pill)),
        ),
      ),
      next: Tooltip(
        message: L10n.of(context).onboardingNext,
        child: Semantics(
          button: true,
          label: L10n.of(context).onboardingNext,
          child: SizedBox(
            width: kWanxMinTouchTarget,
            height: kWanxMinTouchTarget,
            child: Icon(
              Icons.arrow_forward,
              size: WanxIconSize.standard,
              color:
                  WanxSemantic.accentText(Theme.of(context).brightness),
            ),
          ),
        ),
      ),
      back: Tooltip(
        message: L10n.of(context).onboardingBack,
        child: Semantics(
          button: true,
          label: L10n.of(context).onboardingBack,
          child: SizedBox(
            width: kWanxMinTouchTarget,
            height: kWanxMinTouchTarget,
            child: Icon(
              Icons.arrow_back,
              size: WanxIconSize.standard,
              color: WanxSemantic.secondaryLabel(
                  Theme.of(context).brightness),
            ),
          ),
        ),
      ),
      done: Text(
        L10n.of(context).onboardingDone,
        style: TextStyle(
          fontSize: WanxType.callout,
          height: WanxType.leadingCallout,
          fontWeight: FontWeight.w600,
          color: WanxSemantic.accentText(Theme.of(context).brightness),
        ),
      ),
    );
  }

  Widget _buildSkipButton() {
    return TextButton(
      onPressed: _onIntroEnd,
      style: TextButton.styleFrom(
        minimumSize:
            const Size(kWanxMinTouchTarget, kWanxMinTouchTarget),
      ),
      child: Text(
        L10n.of(context).onboardingSkip,
        style: TextStyle(
          color: WanxSemantic.secondaryLabel(Theme.of(context).brightness),
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }

  PageViewModel _buildWelcomePage() {
    return PageViewModel(
      title: L10n.of(context).onboardingWelcomeTitle,
      body: L10n.of(context).onboardingWelcomeBody,
      image: _buildIconPage(Icons.book_outlined),
      decoration: _getPageDecoration(),
    );
  }

  PageViewModel _buildAppearancePage() {
    return PageViewModel(
      title: '',
      bodyWidget: _buildAppearanceSettings(),
      decoration: _getPageDecoration(),
    );
  }

  PageViewModel _buildSyncPage() {
    return PageViewModel(
      title: L10n.of(context).onboardingSyncTitle,
      bodyWidget: _buildPageWithTip(
        L10n.of(context).onboardingSyncBody,
        L10n.of(context).onboardingSyncTip,
      ),
      image: _buildIconPage(Icons.sync_outlined),
      decoration: _getPageDecoration(),
    );
  }

  PageViewModel _buildAIPage() {
    return PageViewModel(
      title: L10n.of(context).onboardingAiTitle,
      bodyWidget: _buildPageWithTip(
        L10n.of(context).onboardingAiBody,
        L10n.of(context).onboardingAiTip,
      ),
      image: _buildIconPage(Icons.auto_awesome_outlined),
      decoration: _getPageDecoration(),
    );
  }

  PageViewModel _buildCompletePage() {
    return PageViewModel(
      title: L10n.of(context).onboardingCompleteTitle,
      body: L10n.of(context).onboardingCompleteBody,
      image: _buildIconPage(Icons.check_circle_outline),
      decoration: _getPageDecoration(),
    );
  }

  Widget _buildIconPage(IconData icon) {
    return Container(
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.primaryContainer,
        shape: BoxShape.circle,
      ),
      padding: const EdgeInsets.all(WanxSpace.xxl + WanxSpace.sm),
      child: Icon(
        icon,
        size: WanxIconSize.illustration + WanxIconSize.illustration + WanxIconSize.xl,
        color: Theme.of(context).colorScheme.onPrimaryContainer,
      ),
    );
  }

  PageDecoration _getPageDecoration() {
    return PageDecoration(
      titleTextStyle: TextStyle(
        fontSize: WanxType.title1,
        height: WanxType.leadingTitle1,
        fontWeight: FontWeight.w700,
        color: Theme.of(context).colorScheme.onSurface,
      ),
      bodyTextStyle: TextStyle(
        fontSize: WanxType.title3,
        height: WanxType.leadingTitle3,
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ),
      bodyPadding: const EdgeInsets.only(
        left: WanxSpace.page, right: WanxSpace.page, bottom: WanxSpace.lg),
      pageColor: Theme.of(context).scaffoldBackgroundColor,
      imagePadding: const EdgeInsets.symmetric(vertical: WanxSpace.xxl + WanxSpace.sm),
    );
  }

  Widget _buildAppearanceSettings() {
    Widget buildLanguageSelector() {
      final currentLocale = Prefs().locale;
      final currentLanguageCode = currentLocale?.languageCode ?? 'System';
      final currentCountryCode = currentLocale?.countryCode ?? '';
      final currentLanguageTag = currentLanguageCode +
          (currentCountryCode.isNotEmpty ? '-$currentCountryCode' : '');

      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.language,
                color: WanxSemantic.accentText(Theme.of(context).brightness),
                size: WanxIconSize.md,
              ),
              const SizedBox(width: WanxSpace.sm),
              Expanded(
                child: Text(
                  L10n.of(context).settingsAppearanceLanguage,
                  style: TextStyle(
                    fontSize: WanxType.callout,
                    height: WanxType.leadingCallout,
                    fontWeight: FontWeight.w600,
                    color: Theme.of(context).colorScheme.onSurface,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: WanxSpace.md),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: WanxSpace.md, vertical: WanxSpace.xs),
            decoration: BoxDecoration(
              border: Border.all(
                color: Theme.of(context).colorScheme.outline.withAlpha(100),
              ),
              borderRadius: BorderRadius.circular(WanxRadius.sm),
            ),
            child: Semantics(
              label: L10n.of(context).settingsAppearanceLanguage,
              child: DropdownButton<String>(
              isExpanded: true,
              itemHeight: kWanxMinTouchTarget,
              underline: const SizedBox(),
              value: languageOptions.any(
                      (option) => option.values.first == currentLanguageTag)
                  ? currentLanguageTag
                  : 'system',
              onChanged: (String? newValue) {
                if (newValue != null) {
                  setState(() {
                    Prefs().saveLocaleToPrefs(newValue);
                  });
                }
              },
              items: languageOptions
                  .map<DropdownMenuItem<String>>((Map<String, String> option) {
                final displayName = option.keys.first;
                final languageCode = option.values.first;
                return DropdownMenuItem<String>(
                  value: languageCode,
                  child: Text(displayName,
                      maxLines: 1, overflow: TextOverflow.ellipsis),
                );
              }).toList(),
              ),
            ),
          ),
        ],
      );
    }

    Widget buildThemeColorSelector() {
      // User-selectable theme palette (content data, not semantic UI
      // colour): each value must keep matching the ARGB persisted via
      // Prefs.saveThemeToPrefs, so these 12 swatches stay literal.
      final List<Color> themeColors = [
        Colors.purple,
        Colors.indigo,
        Colors.blue,
        Colors.cyan,
        Colors.teal,
        Colors.green,
        Colors.lime,
        Colors.amber,
        Colors.orange,
        Colors.deepOrange,
        Colors.pink,
        Colors.red,
      ]..reversed.toList();

      final currentThemeColor = Prefs().themeColor;

      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.palette,
                color: WanxSemantic.accentText(Theme.of(context).brightness),
                size: WanxIconSize.md,
              ),
              const SizedBox(width: WanxSpace.sm),
              Expanded(
                child: Text(
                  L10n.of(context).settingsAppearanceThemeColor,
                  style: TextStyle(
                    fontSize: WanxType.callout,
                    height: WanxType.leadingCallout,
                    fontWeight: FontWeight.w600,
                    color: Theme.of(context).colorScheme.onSurface,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: WanxSpace.md),
          LayoutBuilder(
            builder: (context, constraints) {
              // Keep every swatch at least 48dp: fewer columns on
              // narrow screens instead of shrinking the hit region.
              final columns = constraints.maxWidth >=
                      kWanxMinTouchTarget * 6 + WanxSpace.sm * 5
                  ? 6
                  : constraints.maxWidth >=
                          kWanxMinTouchTarget * 4 + WanxSpace.sm * 3
                      ? 4
                      : 3;
              return GridView.builder(
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: columns,
                  mainAxisSpacing: WanxSpace.sm,
                  crossAxisSpacing: WanxSpace.sm,
                  childAspectRatio: 1,
                ),
                itemCount: themeColors.length,
                itemBuilder: (context, index) {
                  final color = themeColors[index];
                  final isSelected =
                      color.toARGB32() == currentThemeColor.toARGB32();
                  final label =
                      '${L10n.of(context).settingsAppearanceThemeColor} ${index + 1}';
                  return Semantics(
                    button: true,
                    selected: isSelected,
                    label: label,
                    child: Tooltip(
                      message: label,
                      child: Material(
                        color: Theme.of(context)
                            .colorScheme
                            .surface
                            .withAlpha(0),
                        shape: const CircleBorder(),
                        clipBehavior: Clip.antiAlias,
                        child: InkWell(
                          customBorder: const CircleBorder(),
                          onTap: () {
                            setState(() {
                              Prefs().saveThemeToPrefs(color.toARGB32());
                            });
                          },
                          child: Container(
                            constraints: const BoxConstraints(
                              minWidth: kWanxMinTouchTarget,
                              minHeight: kWanxMinTouchTarget,
                            ),
                            decoration: BoxDecoration(
                              color: color,
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: isSelected
                                    ? Theme.of(context).colorScheme.onSurface
                                    : Theme.of(context)
                                        .colorScheme
                                        .surface
                                        .withAlpha(0),
                                width: 2,
                              ),
                              boxShadow: [
                                BoxShadow(
                                  color: Theme.of(context)
                                      .colorScheme
                                      .shadow
                                      .withAlpha(30),
                                  blurRadius: 2,
                                  offset: const Offset(0, 1),
                                ),
                                if (isSelected)
                                  BoxShadow(
                                    color: color.withAlpha(100),
                                    blurRadius: WanxSpace.sm,
                                    spreadRadius: 1,
                                  ),
                              ],
                            ),
                            child: isSelected
                                ? Icon(
                                    Icons.check,
                                    color: color.computeLuminance() > 0.5
                                        ? WanxSemantic.labelLight
                                        : WanxSemantic.labelDark,
                                    size: WanxIconSize.md,
                                  )
                                : null,
                          ),
                        ),
                      ),
                    ),
                  );
                },
              );
            },
          ),
        ],
      );
    }

    return Consumer<Prefs>(
      builder: (context, prefs, child) {
        return SingleChildScrollView(
          child: Column(
            children: [
              Column(
                children: [
                  Container(
                    padding: const EdgeInsets.all(WanxSpace.lg),
                    decoration: BoxDecoration(
                      color: Theme.of(context).colorScheme.primaryContainer,
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      Icons.palette_outlined,
                      size: WanxIconSize.illustration,
                      color:
                          Theme.of(context).colorScheme.onPrimaryContainer,
                    ),
                  ),
                  const SizedBox(height: WanxSpace.lg),
                  Text(
                    L10n.of(context).settingsAppearance,
                    style: TextStyle(
                      fontSize: WanxType.title2,
                      fontWeight: FontWeight.w700,
                      color: Theme.of(context).colorScheme.onSurface,
                    ),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: WanxSpace.sm),
                  Text(
                    L10n.of(context).customizeYourExperience,
                    style: TextStyle(
                      fontSize: WanxType.callout,
                      color: WanxSemantic.secondaryLabel(
                          Theme.of(context).brightness),
                    ),
                    textAlign: TextAlign.center,
                  ),
                ],
              ),
              const SizedBox(height: WanxSpace.xl),
              buildLanguageSelector(),
              const SizedBox(height: WanxSpace.md),
              Row(
                children: [
                  Icon(
                    Icons.contrast,
                    color: WanxSemantic.accentText(Theme.of(context).brightness),
                    size: WanxIconSize.md,
                  ),
                  const SizedBox(width: WanxSpace.sm),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          L10n.of(context).eInkMode,
                          style: TextStyle(
                            fontSize: WanxType.callout,
                            fontWeight: FontWeight.w600,
                            color: Theme.of(context).colorScheme.onSurface,
                          ),
                        ),
                        Text(
                          L10n.of(context).optimizedForEInkDisplays,
                          style: TextStyle(
                            fontSize: WanxType.caption1,
                            color: WanxSemantic.secondaryLabel(
                              Theme.of(context).brightness),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Semantics(
                    label: L10n.of(context).eInkMode,
                    toggled: prefs.eInkMode,
                    child: Switch(
                    value: prefs.eInkMode,
                    onChanged: (value) {
                      setState(() {
                        if (value) {
                          prefs.saveThemeModeToPrefs('light');
                        }
                        prefs.eInkMode = value;
                      });
                    },
                    ),
                  ),
                ],
              ),
              const SizedBox(height: WanxSpace.xl),
              buildThemeColorSelector(),
              const SizedBox(height: WanxSpace.xl),
              Container(
                padding: const EdgeInsets.all(WanxSpace.lg),
                decoration: BoxDecoration(
                  color: WanxTone.info.background(Theme.of(context).colorScheme),
                  borderRadius: BorderRadius.circular(WanxRadius.md),
                  border: Border.all(
                    color: Theme.of(context).colorScheme.outlineVariant,
                  ),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.info_outline,
                      color: WanxTone.info
                          .foreground(Theme.of(context).colorScheme),
                      size: WanxIconSize.sm,
                    ),
                    const SizedBox(width: WanxSpace.sm),
                    Expanded(
                      child: Text(
                        L10n.of(context).moreDisplayOptionsTip,
                        style: TextStyle(
                          fontSize: WanxType.footnote,
                          color: WanxTone.info
                              .foreground(Theme.of(context).colorScheme),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: WanxSpace.lg),
            ],
          ),
        );
      },
    );
  }

  Widget _buildPageWithTip(String bodyText, String tipText) {
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Text(
          bodyText,
          style: TextStyle(
            fontSize: WanxType.title3,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: WanxSpace.xxl),
        Container(
          padding: const EdgeInsets.all(WanxSpace.lg),
          decoration: BoxDecoration(
            color: WanxTone.info.background(Theme.of(context).colorScheme),
            borderRadius: BorderRadius.circular(WanxRadius.md),
            border: Border.all(
              color: Theme.of(context).colorScheme.outlineVariant,
            ),
          ),
          child: Row(
            children: [
              Icon(
                Icons.info_outline,
                color: WanxTone.info
                    .foreground(Theme.of(context).colorScheme),
                size: WanxIconSize.sm,
              ),
              const SizedBox(width: WanxSpace.sm),
              Expanded(
                child: Text(
                  tipText,
                  style: TextStyle(
                    fontSize: WanxType.footnote,
                    color: WanxTone.info
                        .foreground(Theme.of(context).colorScheme),
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  void _onIntroEnd() async {
    widget.onComplete();
  }
}
