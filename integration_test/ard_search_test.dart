/// Integration test for searching ARD Sounds and adding what it finds,
/// against the live ARD API.
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lauschi/core/ard/ard_providers.dart';
import 'package:lauschi/core/auth/pin_service.dart';
import 'package:lauschi/core/database/tile_item_repository.dart';
import 'package:lauschi/core/database/tile_repository.dart';
import 'package:lauschi/features/parent/widgets/ard_episode_row.dart';
import 'package:patrol/patrol.dart';

import 'ard_helpers.dart';
import 'helpers.dart';

/// Open "Inhalte entdecken" from the empty home screen. ARD Sounds is the
/// first tab.
Future<void> _openArdSearch(PatrolIntegrationTester $) async {
  await pumpApp($, prefs: {'onboarding_complete': true});
  await clearAppState($);
  getContainer($).read(parentAuthProvider.notifier).authenticate();
  await $.tester.tap(find.byKey(const Key('add_content_button')));
  await waitForCondition(
    $,
    () async => find.text('ALLE SENDUNGEN').evaluate().isNotEmpty,
    description: 'ARD shows',
    timeout: const Duration(seconds: 30),
  );
}

/// Type [query] and wait until ARD has answered.
Future<void> _search(PatrolIntegrationTester $, String query) async {
  await $.tester.enterText(find.byType(TextField), query);
  await waitForCondition(
    $,
    () async => getContainer($).read(ardEpisodeSearchProvider(query)).hasValue,
    description: 'ARD results for "$query"',
    timeout: const Duration(seconds: 20),
  );
  await pumpFrames($);
}

void main() {
  patrolTest('search finds shows and episodes of kids shows only', ($) async {
    await _openArdSearch($);
    final container = getContainer($);
    final shows = await container.read(ardKidsShowsProvider.future);
    final showIds = {for (final show in shows) show.id};

    // Typos, umlauts written as two letters, and words that also turn up in
    // ARD's shows for adults.
    for (final query in ['pumukl', 'raeuber', 'sandmännchen', 'weihnachten']) {
      await _search($, query);

      final episodes =
          container.read(ardEpisodeSearchProvider(query)).requireValue;
      expect(episodes, isNotEmpty, reason: 'no episodes for "$query"');
      expect(
        showIds,
        containsAll({for (final e in episodes) e.programSetId}),
        reason: '"$query" shows episodes of other shows',
      );
    }

    await _search($, 'pumukl');
    expect(find.text('SENDUNGEN'), findsOneWidget);
    expect(find.textContaining('Pumuckl'), findsWidgets);
  });

  patrolTest('an episode found by search can be added', ($) async {
    await _openArdSearch($);
    final container = getContainer($);

    await _search($, 'drache');
    final row = find.byType(ArdEpisodeRow).first;
    final ArdEpisodeRow(:item, :show) = $.tester.widget<ArdEpisodeRow>(row);
    await $.tester.tap(row);

    final items = container.read(tileItemRepositoryProvider);
    await waitForCondition(
      $,
      () async => (await items.getAll()).isNotEmpty,
      description: 'the episode in the database',
    );
    await pumpFrames($);

    expect((await items.getAll()).single.providerUri, item.providerUri);
    final tiles = await container.read(tileRepositoryProvider).getAll();
    expect(tiles.single.title, show.title);
    expect(find.byIcon(Icons.check_circle), findsOneWidget);
  });
}
