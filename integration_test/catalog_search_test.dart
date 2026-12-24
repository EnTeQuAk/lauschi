/// Integration test for searching the catalog and adding what it finds.
///
/// Types the way parents do, typos included, against the shipped catalog and
/// the live Apple Music store. Needs Apple Music connected on the device, see
/// the `test-integration` task.
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lauschi/core/apple_music/apple_music_session.dart';
import 'package:lauschi/core/auth/pin_service.dart';
import 'package:lauschi/core/database/tile_item_repository.dart';
import 'package:lauschi/core/database/tile_repository.dart';
import 'package:lauschi/core/providers/provider_type.dart';
import 'package:lauschi/features/parent/screens/browse_catalog/catalog_search_notifier.dart';
import 'package:lauschi/features/parent/screens/browse_catalog/screen.dart';
import 'package:lauschi/features/parent/screens/browse_catalog/widgets/catalog_hero_card.dart';
import 'package:lauschi/features/parent/screens/browse_catalog/widgets/search_result_tile.dart';
import 'package:patrol/patrol.dart';

import 'ard_helpers.dart';
import 'helpers.dart';

const _provider = ProviderType.appleMusic;

/// What parents type, and the series that has to be the first card.
const _queries = {
  'drei fragezeichen': 'die_drei_fragezeichen_kids',
  'die drei !!!': 'die_drei_ausrufezeichen',
  'Bibi Tina': 'bibi_und_tina',
  'benjamin blumchen': 'benjamin_bluemchen',
  'pawpatrol': 'paw_patrol',
  // The apostrophe an iPhone keyboard types.
  'Käpt’n Sharky': 'kaept_n_sharky',
  '5 freunde': 'fuenf_freunde',
  'bibi blocksbreg': 'bibi_blocksberg',
  'hexe lili': 'hexe_lilli',
  'pipi langstrumpf': 'pippi_langstrumpf',
};

/// The one on this tab. While the tabs slide, the ARD tab's is there as well.
final _searchField = find.descendant(
  of: find.byType(BrowseCatalogScreen),
  matching: find.byType(TextField),
);

/// Open "Inhalte entdecken" from the empty home screen, on the Apple Music tab.
Future<void> _openAppleMusicSearch(PatrolIntegrationTester $) async {
  await pumpApp($, prefs: {'onboarding_complete': true});
  await clearAppState($);
  final container = getContainer($);

  await waitForCondition(
    $,
    () async => container.read(appleMusicSessionProvider) is! AppleMusicLoading,
    description: 'Apple Music auth to settle',
    timeout: const Duration(seconds: 30),
  );
  expect(
    container.read(appleMusicSessionProvider),
    isA<AppleMusicAuthenticated>(),
    reason: 'Run `mise run dev` and connect Apple Music first.',
  );

  container.read(parentAuthProvider.notifier).authenticate();
  await $.tester.tap(find.byKey(const Key('add_content_button')));
  await pumpFrames($);
  await $.tester.tap(find.text('Apple Music'));
  await waitForCondition(
    $,
    () async => _searchField.evaluate().isNotEmpty,
    description: 'search field',
  );
}

/// Type [query] and wait until the store has answered.
Future<void> _search(PatrolIntegrationTester $, String query) async {
  final container = getContainer($);
  CatalogSearchState state() =>
      container.read(catalogSearchProvider(_provider));

  // An empty field resets the search, so the wait can't end on the results
  // of the query before.
  await $.tester.enterText(_searchField, '');
  await $.pump();
  expect(state().hasSearched, isFalse);

  await $.tester.enterText(_searchField, query);
  await waitForCondition(
    $,
    () async => state().hasSearched && !state().isSearching,
    description: 'store results for "$query"',
    timeout: const Duration(seconds: 20),
  );
  await $.pump();
}

void main() {
  patrolTest('search shows the series first and the store results below', (
    $,
  ) async {
    await _openAppleMusicSearch($);

    for (final MapEntry(key: query, value: id) in _queries.entries) {
      await _search($, query);

      final cards = $.tester.widgetList<CatalogHeroCard>(
        find.byType(CatalogHeroCard),
      );
      expect(cards, isNotEmpty, reason: '"$query" shows no series');
      expect(cards.first.series.id, id, reason: 'first card for "$query"');
      expect(
        getContainer($).read(catalogSearchProvider(_provider)).albums,
        isNotEmpty,
        reason: 'the store finds nothing for "$query"',
      );
    }

    // Not in the catalog, but the store has it.
    await _search($, 'Taylor Swift');
    expect(find.byType(CatalogHeroCard), findsNothing);
    expect(find.byType(SearchResultTile), findsWidgets);
  });

  patrolTest('a series found with a typo can be added', ($) async {
    await _openAppleMusicSearch($);
    final container = getContainer($);

    await _search($, 'pipi langstrumpf');
    final card = find.byType(CatalogHeroCard).first;
    final series = $.tester.widget<CatalogHeroCard>(card).series;
    final albums = series.albumsForProvider(_provider);

    await $.tester.tap(card);
    await pumpFrames($);
    await $.tester.tap(find.text('${albums.length} Folgen hinzufügen'));

    final items = container.read(tileItemRepositoryProvider);
    await waitForCondition(
      $,
      () async => (await items.getAll()).length == albums.length,
      description: '${albums.length} episodes in the database',
      timeout: const Duration(seconds: 30),
    );
    final tiles = await container.read(tileRepositoryProvider).getAll();
    expect(tiles.map((t) => t.title), [series.title]);
    expect(
      {for (final item in await items.getAll()) item.providerUri},
      {for (final album in albums) album.uri},
    );
  });
}
