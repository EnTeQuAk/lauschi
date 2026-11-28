import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:lauschi/core/feature_flags.dart';
import 'package:lauschi/core/router/app_router.dart';
import 'package:lauschi/core/theme/app_theme.dart';
import 'package:lauschi/features/onboarding/screens/onboarding/widgets/connect_providers_page.dart';
import 'package:lauschi/features/onboarding/screens/onboarding/widgets/pin_setup_page.dart';
import 'package:lauschi/features/onboarding/screens/onboarding/widgets/welcome_page.dart';
import 'package:lauschi/features/onboarding/screens/onboarding_provider.dart';

enum OnboardingStep { welcome, pin, connectProviders }

/// The steps of the first launch, in order.
///
/// The PIN comes before connecting a streaming provider: signing in and
/// subscription offers belong behind the parental gate (App Review
/// Guideline 1.3), and the PIN is that gate.
List<OnboardingStep> onboardingSteps({required bool hasStreamingProviders}) => [
  OnboardingStep.welcome,
  OnboardingStep.pin,
  if (hasStreamingProviders) OnboardingStep.connectProviders,
];

/// Onboarding for first launch.
///
/// With streaming providers: Welcome → Set PIN → Connect Providers
/// Without: Welcome → Set PIN
class OnboardingScreen extends ConsumerStatefulWidget {
  const OnboardingScreen({super.key});

  @override
  ConsumerState<OnboardingScreen> createState() => _OnboardingScreenState();
}

class _OnboardingScreenState extends ConsumerState<OnboardingScreen> {
  final _pageController = PageController();
  int _currentPage = 0;

  static final _steps = onboardingSteps(
    hasStreamingProviders:
        FeatureFlags.enableSpotify || FeatureFlags.enableAppleMusic,
  );

  /// The last step finishes onboarding, every other one moves on.
  Widget _page(OnboardingStep step) {
    final done = step == _steps.last ? _complete : _next;
    return switch (step) {
      OnboardingStep.welcome => WelcomePage(onNext: done),
      OnboardingStep.pin => PinSetupPage(onComplete: done),
      OnboardingStep.connectProviders => ConnectProvidersPage(onNext: done),
    };
  }

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  void _next() {
    if (_currentPage < _steps.length - 1) {
      _pageController.nextPage(
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeInOut,
      );
    }
  }

  Future<void> _complete() async {
    await ref.read(onboardingCompleteProvider.notifier).markComplete();
    if (mounted) {
      // Kid home's empty state has a clear "Hörspiel hinzufügen" CTA, no need
      // to dump parents into settings behind another PIN prompt.
      context.go(AppRoutes.kidHome);
    }
  }

  @override
  Widget build(BuildContext context) {
    final pageCount = _steps.length;

    return Scaffold(
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: PageView(
                controller: _pageController,
                onPageChanged: (page) => setState(() => _currentPage = page),
                physics: const NeverScrollableScrollPhysics(),
                children: [for (final step in _steps) _page(step)],
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(bottom: AppSpacing.xl),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: List.generate(pageCount, (index) {
                  return Semantics(
                    label: 'Seite ${index + 1} von $pageCount',
                    selected: index == _currentPage,
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 200),
                      margin: const EdgeInsets.symmetric(horizontal: 4),
                      width: index == _currentPage ? 24 : 8,
                      height: 8,
                      decoration: BoxDecoration(
                        color:
                            index == _currentPage
                                ? AppColors.primary
                                : AppColors.surfaceDim,
                        borderRadius: const BorderRadius.all(AppRadius.pill),
                      ),
                    ),
                  );
                }),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
