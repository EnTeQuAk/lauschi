import 'package:flutter_test/flutter_test.dart';
import 'package:lauschi/features/onboarding/screens/onboarding/screen.dart';

/// The parent sets the PIN before anything that signs in to a store or
/// offers a subscription, so that never happens outside the parental gate
/// (App Review Guideline 1.3).
void main() {
  test('with streaming providers, the PIN comes before connecting', () {
    expect(onboardingSteps(hasStreamingProviders: true), [
      OnboardingStep.welcome,
      OnboardingStep.pin,
      OnboardingStep.connectProviders,
    ]);
  });

  test('without streaming providers, there is nothing to connect', () {
    expect(onboardingSteps(hasStreamingProviders: false), [
      OnboardingStep.welcome,
      OnboardingStep.pin,
    ]);
  });
}
