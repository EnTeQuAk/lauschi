import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lauschi/core/ard/ard_api.dart';
import 'package:lauschi/core/ard/ard_models.dart';
import 'package:lauschi/core/database/app_database.dart';
import 'package:lauschi/core/database/tile_item_repository.dart';
import 'package:lauschi/core/database/tile_repository.dart';
import 'package:lauschi/core/theme/app_theme.dart';
import 'package:lauschi/features/parent/screens/ard_show_detail/screen.dart';

const _offline = ArdApiException('offline', isNetworkError: true);

class _OfflineArdApi extends ArdApi {
  _OfflineArdApi({required this.hasShow});

  /// Whether the show still loaded before the connection was gone.
  final bool hasShow;

  @override
  Future<ArdProgramSet?> getProgramSet(String id) async =>
      hasShow ? ArdProgramSet(id: id, title: 'Ohrenbär') : throw _offline;

  @override
  Future<ArdItemPage> getItems({
    required String programSetId,
    int first = 50,
    String? after,
    bool publishedOnly = true,
  }) async => throw _offline;
}

ArdItem _episode(int i) => ArdItem(
  id: '$i',
  title: 'Folge $i',
  publishDate: DateTime(2026),
  audios: [ArdAudio(url: 'https://example.com/$i.mp3', mimeType: 'audio/mp3')],
);

/// A show with [episodes] episodes, served in pages like ARD does.
class _ShowArdApi extends ArdApi {
  _ShowArdApi({required this.episodes, required this.countFails});

  final int episodes;
  final bool countFails;

  @override
  Future<ArdProgramSet?> getProgramSet(String id) async =>
      ArdProgramSet(id: id, title: 'Ohrenbär');

  @override
  Future<ArdItemPage> getItems({
    required String programSetId,
    int first = 50,
    String? after,
    bool publishedOnly = true,
  }) async => ArdItemPage(
    items: [for (var i = 0; i < episodes && i < first; i++) _episode(i)],
    hasNextPage: episodes > first,
    totalCount: episodes,
  );

  @override
  Future<Set<String>> getEpisodeUris(String showId) async =>
      countFails
          ? throw _offline
          : {for (var i = 0; i < episodes; i++) _episode(i).providerUri};
}

void main() {
  for (final (hasShow, message) in [
    (false, 'Sendung konnte nicht geladen werden'),
    (true, 'Folgen konnten nicht geladen werden'),
  ]) {
    testWidgets('offline it says at once: $message', (tester) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            ardApiProvider.overrideWithValue(_OfflineArdApi(hasShow: hasShow)),
            existingItemUrisProvider.overrideWithValue(const {}),
          ],
          child: MaterialApp(
            theme: buildAppTheme(),
            home: const ArdShowDetailScreen(showId: '1'),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(find.text(message), findsOneWidget);

      // Riverpod keeps trying with a timer, which stops with the screen.
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 10));
    });
  }

  group('the button that adds the rest', () {
    late AppDatabase db;
    late ProviderContainer container;

    Future<void> pumpScreen(
      WidgetTester tester, {
      required int episodes,
      Set<int> added = const {},
      bool countFails = false,
      String? tileToFill,
    }) async {
      db = AppDatabase.forTesting(NativeDatabase.memory());
      container = ProviderContainer(
        overrides: [
          ardApiProvider.overrideWithValue(
            _ShowArdApi(episodes: episodes, countFails: countFails),
          ),
          appDatabaseProvider.overrideWithValue(db),
        ],
      );
      final tiles = container.read(tileRepositoryProvider);
      final own = await tiles.insert(title: 'Ohrenbär');
      final target =
          tileToFill == null ? null : await tiles.insert(title: tileToFill);
      for (final i in added) {
        await container
            .read(tileItemRepositoryProvider)
            .insertArdEpisode(
              title: _episode(i).title,
              providerUri: _episode(i).providerUri,
              audioUrl: _episode(i).bestAudioUrl!,
              tileId: own,
            );
      }
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: buildAppTheme(),
            home: ArdShowDetailScreen(showId: '1', autoAssignTileId: target),
          ),
        ),
      );
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 10));
      }
    }

    Future<void> tearDownScreen(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox());
      container.dispose();
      await tester.pump(const Duration(seconds: 10));
      await db.close();
    }

    final button = find.byKey(const Key('add_all_episodes'));

    for (final (name, episodes, added, label) in [
      ('counts what is missing', 3, {0}, '2 Folgen hinzufügen'),
      ('speaks of a single episode', 3, {0, 1}, '1 Folge hinzufügen'),
      // 60 is more than the first page has, and 55 isn't on it.
      ('counts beyond the first page', 60, {0, 55}, '58 Folgen hinzufügen'),
    ]) {
      testWidgets(name, (tester) async {
        await pumpScreen(tester, episodes: episodes, added: added);
        expect(
          find.descendant(of: button, matching: find.text(label)),
          findsOneWidget,
        );
        await tearDownScreen(tester);
      });
    }

    testWidgets('is gone once a long show is complete', (tester) async {
      await pumpScreen(
        tester,
        episodes: 60,
        added: {for (var i = 0; i < 60; i++) i},
      );
      expect(button, findsNothing);
      await tearDownScreen(tester);
    });

    testWidgets('names no number when it is unknown', (tester) async {
      await pumpScreen(tester, episodes: 60, countFails: true);
      expect(find.text('Alle Folgen hinzufügen'), findsOneWidget);
      await tearDownScreen(tester);
    });

    testWidgets('counts episodes of other tiles when you fill a tile', (
      tester,
    ) async {
      await pumpScreen(
        tester,
        episodes: 3,
        added: {0},
        tileToFill: 'Gute Nacht',
      );
      expect(find.text('3 Folgen hinzufügen'), findsOneWidget);
      await tearDownScreen(tester);
    });
  });
}
