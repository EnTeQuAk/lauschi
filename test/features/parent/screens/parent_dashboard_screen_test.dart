import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lauschi/core/apple_music/apple_music_auth.dart';
import 'package:lauschi/core/apple_music/apple_music_session.dart';
import 'package:lauschi/core/database/tile_repository.dart';
import 'package:lauschi/core/providers/provider_auth.dart';
import 'package:lauschi/core/providers/provider_registry.dart';
import 'package:lauschi/core/providers/provider_type.dart';
import 'package:lauschi/core/theme/app_theme.dart';
import 'package:lauschi/core/ui/connect_consent_note.dart';
import 'package:lauschi/features/parent/screens/parent_dashboard_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _DisconnectedAppleMusic extends AppleMusicSession {
  @override
  AppleMusicState build() => AppleMusicUnauthenticated();
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('screen readers name the button that leaves parent mode', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [allTilesProvider.overrideWith((_) => Stream.value([]))],
        child: MaterialApp(
          theme: buildAppTheme(),
          home: const ParentDashboardScreen(),
        ),
      ),
    );
    await tester.pump();

    expect(
      tester.getSemantics(find.byKey(const Key('exit_parent_mode'))),
      matchesSemantics(
        tooltip: 'Eltern-Bereich verlassen',
        isButton: true,
        hasTapAction: true,
        hasFocusAction: true,
        hasEnabledState: true,
        isEnabled: true,
        isFocusable: true,
      ),
    );
    semantics.dispose();
  });

  // A tap on a disconnected provider starts its login right away.
  for (final (state, note) in [
    (ProviderAuthState.unauthenticated, findsOneWidget),
    (ProviderAuthState.loading, findsNothing),
    (ProviderAuthState.authenticated, findsNothing),
  ]) {
    testWidgets('consent note with Apple Music ${state.name}', (tester) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            allTilesProvider.overrideWith((_) => Stream.value([])),
            appleMusicSessionProvider.overrideWith(_DisconnectedAppleMusic.new),
            providerRegistryProvider.overrideWith(
              (ref) => [
                ProviderInfo(
                  type: ProviderType.appleMusic,
                  auth: AppleMusicProviderAuth(
                    ref.read(appleMusicSessionProvider.notifier),
                  ),
                  authState: state,
                ),
              ],
            ),
          ],
          child: MaterialApp(
            theme: buildAppTheme(),
            home: const ParentDashboardScreen(),
          ),
        ),
      );
      await tester.pump();

      expect(find.byType(ConnectConsentNote), note);
    });
  }
}
