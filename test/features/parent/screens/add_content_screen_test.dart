import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lauschi/core/apple_music/apple_music_auth.dart';
import 'package:lauschi/core/apple_music/apple_music_session.dart';
import 'package:lauschi/core/providers/provider_auth.dart';
import 'package:lauschi/core/providers/provider_registry.dart';
import 'package:lauschi/core/providers/provider_type.dart';
import 'package:lauschi/core/theme/app_theme.dart';
import 'package:lauschi/core/ui/connect_consent_note.dart';
import 'package:lauschi/features/parent/screens/add_content_screen.dart';

class _DisconnectedAppleMusic extends AppleMusicSession {
  @override
  AppleMusicState build() => AppleMusicUnauthenticated();
}

Future<void> _pumpDisconnectedAppleMusic(WidgetTester tester) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        appleMusicSessionProvider.overrideWith(_DisconnectedAppleMusic.new),
        providerRegistryProvider.overrideWith(
          (ref) => [
            ProviderInfo(
              type: ProviderType.appleMusic,
              auth: AppleMusicProviderAuth(
                ref.read(appleMusicSessionProvider.notifier),
              ),
              authState: ProviderAuthState.unauthenticated,
            ),
          ],
        ),
      ],
      child: MaterialApp(
        theme: buildAppTheme(),
        home: const AddContentScreen(),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  testWidgets('the connect button comes with the consent note', (tester) async {
    await _pumpDisconnectedAppleMusic(tester);

    expect(find.text('Mit Apple Music verbinden'), findsOneWidget);
    expect(find.byType(ConnectConsentNote), findsOneWidget);
  });

  testWidgets('the connect button can be scrolled to on a short screen', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(568, 320);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await _pumpDisconnectedAppleMusic(tester);

    final button = find.text('Mit Apple Music verbinden');
    await tester.ensureVisible(button);
    await tester.pump();

    expect(button.hitTestable(), findsOneWidget);
  });
}
