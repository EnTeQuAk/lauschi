import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:lauschi/core/ard/ard_api.dart';
import 'package:lauschi/core/ard/ard_models.dart';
import 'package:lauschi/core/auth/pin_service.dart';
import 'package:lauschi/core/database/tile_item_repository.dart';
import 'package:lauschi/core/database/tile_repository.dart';
import 'package:lauschi/core/providers/provider_type.dart';
import 'package:lauschi/core/router/app_router.dart';
import 'package:lauschi/core/spotify/spotify_session.dart';
import 'package:lauschi/core/theme/app_theme.dart';
import 'package:lauschi/features/onboarding/screens/onboarding_provider.dart';
import 'package:lauschi/features/parent/screens/add_content_screen.dart';
import 'package:lauschi/features/parent/screens/ard_show_detail/screen.dart';
import 'package:lauschi/features/player/player_provider.dart';
import 'package:lauschi/features/player/player_state.dart';
import 'package:mocktail/mocktail.dart';

Widget _buildApp(ProviderContainer container) {
  return UncontrolledProviderScope(
    container: container,
    child: Consumer(
      builder: (context, ref, _) {
        final router = ref.watch(appRouterProvider);
        return MaterialApp.router(theme: buildAppTheme(), routerConfig: router);
      },
    ),
  );
}

/// Override providers that require platform channels or async init.
/// Returns a list of overrides for the standard "everything is ready"
/// state: onboarding done, parent authenticated. Tests that exercise
/// the redirect gates override these explicitly.
List<Override> _testOverrides({
  bool onboardingDone = true,
  bool parentAuthenticated = true,
}) => [
  spotifySessionProvider.overrideWith(_FakeSession.new),
  playerProvider.overrideWith(_FakePlayerNotifier.new),
  allTileItemsProvider.overrideWith((_) => Stream.value([])),
  ungroupedItemsProvider.overrideWith((_) => Stream.value([])),
  allTilesProvider.overrideWith((_) => Stream.value([])),
  onboardingCompleteProvider.overrideWith(
    () => onboardingDone ? _FakeOnboarding.completed() : _FakeOnboarding.todo(),
  ),
  parentAuthProvider.overrideWith(
    () =>
        parentAuthenticated
            ? _FakeParentAuth.authenticated()
            : _FakeParentAuth.locked(),
  ),
];

/// Returns the current router location for [container]. Used by the
/// route-change context-asserts so we can prove navigation actually
/// happened, not just that some text is visible on screen.
String _currentLocation(ProviderContainer container) {
  return _currentUri(container).path;
}

Uri _currentUri(ProviderContainer container) {
  return container
      .read(appRouterProvider)
      .routerDelegate
      .currentConfiguration
      .uri;
}

void main() {
  testWidgets('app starts on kid home route', (tester) async {
    final container = ProviderContainer(overrides: _testOverrides());
    addTearDown(container.dispose);

    await tester.pumpWidget(_buildApp(container));
    await tester.pump();

    expect(
      _currentLocation(container),
      AppRoutes.kidHome,
      reason: 'fresh app with onboarding done lands on /',
    );
    expect(find.text('Meine Hörspiele'), findsOneWidget);
  });

  testWidgets('navigating to /player renders player placeholder', (
    tester,
  ) async {
    final container = ProviderContainer(overrides: _testOverrides());
    addTearDown(container.dispose);

    await tester.pumpWidget(_buildApp(container));
    await tester.pump();

    // Baseline: we start on kid home.
    expect(_currentLocation(container), AppRoutes.kidHome);

    container.read(appRouterProvider).go(AppRoutes.player);
    await tester.pump();
    await tester.pump();

    // Context-assert: route actually changed. Without this, finding
    // a play_arrow icon could match an icon on the kid home screen
    // (false positive).
    expect(_currentLocation(container), AppRoutes.player);

    // Full player renders play/pause button and collapse handle.
    expect(find.byIcon(Icons.play_arrow_rounded), findsAtLeastNWidgets(1));
  });

  testWidgets('navigating to /parent renders parent dashboard', (tester) async {
    final container = ProviderContainer(overrides: _testOverrides());
    addTearDown(container.dispose);

    await tester.pumpWidget(_buildApp(container));
    await tester.pump();

    expect(_currentLocation(container), AppRoutes.kidHome);

    container.read(appRouterProvider).go(AppRoutes.parentDashboard);
    await tester.pump();
    await tester.pump();

    // Context-assert: route actually changed AND we're not on the
    // PIN gate. Both are required because the same provider override
    // could fail in two different ways.
    expect(_currentLocation(container), AppRoutes.parentDashboard);

    // Parent dashboard renders with settings title.
    expect(find.text('Einstellungen'), findsAtLeastNWidgets(1));
  });

  // ── PIN gate ───────────────────────────────────────────────────────

  testWidgets(
    'navigating to /parent while not authenticated redirects to /pin',
    (tester) async {
      // Security-critical: this is the gate that keeps kids out of
      // parent mode. The 3 tests above all override `parentAuthProvider`
      // to true, so they bypass this gate entirely. This test exercises
      // the actual redirect.
      final container = ProviderContainer(
        overrides: _testOverrides(parentAuthenticated: false),
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(_buildApp(container));
      await tester.pump();

      container.read(appRouterProvider).go(AppRoutes.parentDashboard);
      await tester.pump();
      await tester.pump();

      expect(
        _currentLocation(container),
        AppRoutes.pinEntry,
        reason:
            '/parent must redirect to /pin when parentAuthProvider '
            'returns false',
      );
    },
  );

  testWidgets(
    'navigating to a parent subroute while not authenticated also redirects',
    (tester) async {
      // Verifies the redirect uses startsWith('/parent'), not exact
      // match. If someone changed the redirect logic to == '/parent',
      // /parent/tiles would slip through. This test catches that
      // regression by attempting to navigate directly to a subroute.
      final container = ProviderContainer(
        overrides: _testOverrides(parentAuthenticated: false),
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(_buildApp(container));
      await tester.pump();

      container.read(appRouterProvider).go(AppRoutes.parentSettings);
      await tester.pump();
      await tester.pump();

      expect(
        _currentLocation(container),
        AppRoutes.pinEntry,
        reason: '/parent/* subroutes must also be PIN-gated',
      );
    },
  );

  testWidgets('the PIN gate remembers where the parent was going', (
    tester,
  ) async {
    final container = ProviderContainer(
      overrides: _testOverrides(parentAuthenticated: false),
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(_buildApp(container));
    await tester.pump();

    container
        .read(appRouterProvider)
        .go('${AppRoutes.parentAddContent}?tileId=t1');
    await tester.pump();
    await tester.pump();

    final uri = _currentUri(container);
    expect(uri.path, AppRoutes.pinEntry);
    expect(
      uri.queryParameters['from'],
      '${AppRoutes.parentAddContent}?tileId=t1',
    );
  });

  testWidgets('the add screen opens the tab named in the URL', (tester) async {
    final container = ProviderContainer(overrides: _testOverrides());
    addTearDown(container.dispose);
    await tester.pumpWidget(_buildApp(container));
    await tester.pump();

    container
        .read(appRouterProvider)
        .go(AppRoutes.parentAddFrom(ProviderType.appleMusic));
    await tester.pump();
    await tester.pump();

    final screen = tester.widget<AddContentScreen>(
      find.byType(AddContentScreen),
    );
    expect(screen.initialTab, ProviderType.appleMusic);
  });

  testWidgets('after the PIN the parent lands where they were going', (
    tester,
  ) async {
    // "Hörspiel hinzufügen" on the empty kid home opens the add screen
    // behind the PIN gate. Landing on the dashboard instead broke the
    // button's promise (#306).
    final pinService = _MockPinService();
    when(() => pinService.verifyPin(any())).thenAnswer((_) async => true);
    final container = ProviderContainer(
      overrides: [
        ..._testOverrides(parentAuthenticated: false),
        pinServiceProvider.overrideWith((ref) => pinService),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(_buildApp(container));
    await tester.pump();

    container.read(appRouterProvider).go(AppRoutes.parentSettings);
    await tester.pump();
    await tester.pump();
    expect(_currentLocation(container), AppRoutes.pinEntry);

    for (final digit in ['1', '2', '3', '4']) {
      await tester.tap(find.text(digit));
      await tester.pump();
    }
    await tester.pump();
    await tester.pump();

    expect(_currentLocation(container), AppRoutes.parentSettings);
  });

  // The parent area opens most screens with push. When the session ends,
  // go_router re-runs the redirect for the location below them only.
  testWidgets('a session ending on a pushed screen returns to that screen', (
    tester,
  ) async {
    final container = ProviderContainer(overrides: _testOverrides());
    addTearDown(container.dispose);
    await tester.pumpWidget(_buildApp(container));
    await tester.pump();

    final router = container.read(appRouterProvider)
      ..go(AppRoutes.parentDashboard);
    await tester.pump();
    await tester.pump();
    unawaited(router.push<void>(AppRoutes.parentSettings));
    await tester.pump();
    await tester.pump();

    container.read(parentAuthProvider.notifier).deauthenticate();
    await tester.pump();
    await tester.pump();

    final uri = _currentUri(container);
    expect(uri.path, AppRoutes.pinEntry);
    expect(uri.queryParameters['from'], AppRoutes.parentSettings);
  });

  // The ARD show and the catalog series take the tile they fill from the
  // URL. go_router's extra would be gone after the PIN screen.
  testWidgets('after the PIN an ARD show still fills its tile', (tester) async {
    final pinService = _MockPinService();
    when(() => pinService.verifyPin(any())).thenAnswer((_) async => true);
    final container = ProviderContainer(
      overrides: [
        ..._testOverrides(parentAuthenticated: false),
        pinServiceProvider.overrideWith((ref) => pinService),
        ardApiProvider.overrideWithValue(_PendingArdApi()),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(_buildApp(container));
    await tester.pump();

    container
        .read(appRouterProvider)
        .go(AppRoutes.parentDiscoverShow('show1', tileId: 't1'));
    await tester.pump();
    await tester.pump();
    for (final digit in ['1', '2', '3', '4']) {
      await tester.tap(find.text(digit));
      await tester.pump();
    }
    await tester.pump();
    await tester.pump();

    final show = tester.widget<ArdShowDetailScreen>(
      find.byType(ArdShowDetailScreen),
    );
    expect(show.autoAssignTileId, 't1');
  });

  group('parentReturnLocation', () {
    test('keeps a parent route with its query', () {
      expect(
        parentReturnLocation('/parent/add?tileId=t1'),
        '/parent/add?tileId=t1',
      );
      expect(parentReturnLocation('/parent'), '/parent');
    });

    test('falls back to the dashboard for anything else', () {
      for (final from in [
        null,
        '',
        '/player',
        '/parentx',
        'https://example.com/parent',
        '//example.com/parent',
      ]) {
        expect(
          parentReturnLocation(from),
          AppRoutes.parentDashboard,
          reason: '$from',
        );
      }
    });
  });

  // ── Onboarding gate ────────────────────────────────────────────────

  testWidgets(
    'fresh app without completed onboarding redirects to /onboarding',
    (tester) async {
      // First-run UX: a brand new install with no preferences set
      // should drop the user into onboarding, not into the empty kid
      // home screen.
      final container = ProviderContainer(
        overrides: _testOverrides(onboardingDone: false),
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(_buildApp(container));
      await tester.pump();
      await tester.pump();

      expect(
        _currentLocation(container),
        AppRoutes.onboarding,
        reason: 'fresh install must land on /onboarding',
      );
    },
  );

  testWidgets(
    'navigating to /onboarding after completion redirects back to /',
    (tester) async {
      // Returning user case: if onboarding is done and the user
      // somehow navigates to /onboarding (deep link, back stack), the
      // redirect should send them home rather than show the welcome
      // flow again.
      final container = ProviderContainer(overrides: _testOverrides());
      addTearDown(container.dispose);

      await tester.pumpWidget(_buildApp(container));
      await tester.pump();

      expect(_currentLocation(container), AppRoutes.kidHome);

      container.read(appRouterProvider).go(AppRoutes.onboarding);
      await tester.pump();
      await tester.pump();

      expect(
        _currentLocation(container),
        AppRoutes.kidHome,
        reason: '/onboarding with onboardingDone=true must redirect to /',
      );
    },
  );

  // ── Path parameter parsing ─────────────────────────────────────────

  // Path parameter parsing (e.g., /tile/:id) is exercised in integration
  // tests which have a real database. Widget tests hang on drift's async
  // initialization when screens try to read from the DB on build.
  // Coverage: integration_test/tile_nesting_test.dart, ard_browse_flow_test.dart

  testWidgets('unknown route lands on kid home', (tester) async {
    // A stale deep link or NFC tag can carry a path no route matches.
    // go_router 18 no longer renders the first route for it and shows
    // its English error page instead, so the router sends such a
    // location to the kid home explicitly.
    final container = ProviderContainer(overrides: _testOverrides());
    addTearDown(container.dispose);

    await tester.pumpWidget(_buildApp(container));
    await tester.pump();

    expect(_currentLocation(container), AppRoutes.kidHome);

    container.read(appRouterProvider).go('/this-does-not-exist');
    await tester.pump();
    await tester.pump();

    expect(_currentLocation(container), AppRoutes.kidHome);
    expect(find.text('Meine Hörspiele'), findsOneWidget);
    expect(find.text('Page Not Found'), findsNothing);
  });

  // Links go to Log as Uri values, which it redacts (#313).
  testWidgets('an unknown location is logged without its query', (
    tester,
  ) async {
    final container = ProviderContainer(overrides: _testOverrides());
    addTearDown(container.dispose);
    final lines = <String>[];
    await runZoned(
      () async {
        await tester.pumpWidget(_buildApp(container));
        await tester.pump();
        container.read(appRouterProvider).go('/nope?code=secret-user-token');
        await tester.pump();
        await tester.pump();
      },
      zoneSpecification: ZoneSpecification(
        print: (self, parent, zone, line) => lines.add(line),
      ),
    );

    final ours = lines.where((l) => l.startsWith('lauschi:')).join('\n');
    expect(ours, contains('No route for location'));
    expect(ours, contains('code=redacted'));
    expect(ours, isNot(contains('secret-user-token')));
  });
}

class _MockPinService extends Mock implements PinService {}

/// ARD lookups that never answer, so the discover screens build without
/// network.
class _PendingArdApi extends ArdApi {
  @override
  Future<List<ArdProgramSet>> getKidsShows() =>
      Completer<List<ArdProgramSet>>().future;

  @override
  Future<ArdProgramSet?> getProgramSet(String id) =>
      Completer<ArdProgramSet?>().future;

  @override
  Future<ArdItemPage> getItems({
    required String programSetId,
    int first = 50,
    String? after,
    bool publishedOnly = true,
  }) => Completer<ArdItemPage>().future;

  @override
  Future<ArdItem?> getItem(String itemId) => Completer<ArdItem?>().future;

  @override
  Future<List<ArdItem>> searchEpisodes(
    String query, {
    required List<String> showIds,
  }) => Completer<List<ArdItem>>().future;
}

class _FakeSession extends SpotifySession {
  @override
  SpotifySessionState build() => const SpotifyUnauthenticated();
}

class _FakePlayerNotifier extends PlayerNotifier {
  @override
  PlaybackState build() => const PlaybackState();
}

class _FakeOnboarding extends OnboardingComplete {
  _FakeOnboarding._(this._value);
  factory _FakeOnboarding.completed() => _FakeOnboarding._(true);
  factory _FakeOnboarding.todo() => _FakeOnboarding._(false);

  final bool _value;

  @override
  bool build() => _value;
}

class _FakeParentAuth extends ParentAuth {
  _FakeParentAuth._(this._value);
  factory _FakeParentAuth.authenticated() => _FakeParentAuth._(true);
  factory _FakeParentAuth.locked() => _FakeParentAuth._(false);

  final bool _value;

  @override
  bool build() => _value;

  @override
  void touch(String location) {}

  // The real one starts the 15-minute session timer, which would outlive
  // the test.
  @override
  void authenticate() => state = true;
}
