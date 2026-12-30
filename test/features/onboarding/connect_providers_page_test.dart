import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lauschi/core/apple_music/apple_music_session.dart';
import 'package:lauschi/core/theme/app_theme.dart';
import 'package:lauschi/core/ui/connect_consent_note.dart';
import 'package:lauschi/features/onboarding/screens/onboarding/widgets/connect_providers_page.dart';

class _DisconnectedAppleMusic extends AppleMusicSession {
  @override
  AppleMusicState build() => AppleMusicUnauthenticated();
}

void main() {
  testWidgets('the connect buttons come with the consent note', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appleMusicSessionProvider.overrideWith(_DisconnectedAppleMusic.new),
        ],
        child: MaterialApp(
          theme: buildAppTheme(),
          home: Scaffold(body: ConnectProvidersPage(onNext: () {})),
        ),
      ),
    );
    await tester.pump();

    expect(find.byType(ConnectConsentNote), findsOneWidget);
  });

  group('discoverIllustration', () {
    test('a build without Spotify shows no Spotify bubble', () {
      expect(
        discoverIllustration(spotify: false),
        'assets/images/branding/lauschi-discover-ard-apple-music.png',
      );
    });

    test('a build with Spotify shows all three providers', () {
      expect(
        discoverIllustration(spotify: true),
        'assets/images/branding/lauschi-discover.png',
      );
    });

    test('both illustrations ship with the app', () {
      for (final spotify in [true, false]) {
        final asset = discoverIllustration(spotify: spotify);
        expect(File(asset).existsSync(), isTrue, reason: asset);
      }
    });
  });
}
