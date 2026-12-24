import 'dart:io';

import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lauschi/core/ard/ard_api.dart';
import 'package:lauschi/core/ard/ard_models.dart';
import 'package:lauschi/core/ard/featured_shows.dart';

ArdItem _item({
  required String id,
  required String title,
  required DateTime publishDate,
  String? programSetTitle,
}) => ArdItem(
  id: id,
  title: title,
  publishDate: publishDate,
  programSetTitle: programSetTitle,
);

class _FakeArdApi extends ArdApi {
  _FakeArdApi({required this.failsFor});

  final bool Function(String showId) failsFor;

  @override
  Future<ArdItemPage> getItems({
    required String programSetId,
    int first = 50,
    String? after,
    bool publishedOnly = true,
  }) async {
    if (failsFor(programSetId)) {
      throw const ArdApiException('offline', isNetworkError: true);
    }
    return ArdItemPage(
      items: [
        ArdItem(
          id: programSetId,
          title: 'Folge aus $programSetId',
          publishDate: DateTime.now(),
          audios: const [
            ArdAudio(url: 'https://example.com/1.mp3', mimeType: 'audio/mp3'),
          ],
        ),
      ],
      totalCount: 1,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('featuredItemsProvider', () {
    // A widget test that ends while the list still loads leaves a future in
    // the cache that never completes. All test files share that cache.
    setUp(rootBundle.clear);

    final shows =
        FeaturedShowsConfig.fromJson(
          File('assets/catalog/ard_featured_shows.json').readAsStringSync(),
        ).shows;

    Future<List<FeaturedItem>> load({
      required bool Function(String showId) failsFor,
    }) {
      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [
          ardApiProvider.overrideWithValue(_FakeArdApi(failsFor: failsFor)),
        ],
      );
      addTearDown(container.dispose);
      final subscription = container.listen(
        featuredItemsProvider.future,
        (_, _) {},
      );
      return subscription.read();
    }

    test('one broken show leaves the others', () async {
      final items = await load(failsFor: (id) => id == shows.first.id);
      expect(items, hasLength(shows.length - 1));
    });

    test('fails when no show loads, so Riverpod tries again', () {
      expect(load(failsFor: (_) => true), throwsA(isA<ArdApiException>()));
    });
  });

  group('FeaturedShowsConfig.fromJson', () {
    test('reads the show ids in order and ignores the names', () {
      const json = '''
{"featured_shows": [
  {"id": "8758580", "name": "Spielraum"},
  {"id": "73442282", "name": "Mikado Hörspiele (NDR)"}
]}
''';
      final config = FeaturedShowsConfig.fromJson(json);
      expect(config.shows.map((s) => s.id), ['8758580', '73442282']);
    });

    test('the bundled list parses', () {
      final config = FeaturedShowsConfig.fromJson(
        File('assets/catalog/ard_featured_shows.json').readAsStringSync(),
      );
      expect(config.shows, isNotEmpty);
    });
  });

  group('groupFeaturedItems', () {
    test('distinct episodes with the same title stay separate', () {
      // A daily show whose episodes all carry the same title must not
      // collapse into one fake "3 Teile" multi-part card.
      final items = [
        _item(
          id: '1',
          title: 'Gute-Nacht-Geschichte',
          publishDate: DateTime(2026, 8),
        ),
        _item(
          id: '2',
          title: 'Gute-Nacht-Geschichte',
          publishDate: DateTime(2026, 8, 2),
        ),
        _item(
          id: '3',
          title: 'Gute-Nacht-Geschichte',
          publishDate: DateTime(2026, 8, 3),
        ),
      ];

      final grouped = groupFeaturedItems(items, 'show-1');

      expect(grouped, hasLength(3));
      expect(grouped.every((g) => !g.isMultiPart), isTrue);
    });

    test('explicit (N/M) parts merge into one multi-part item', () {
      // Input shuffled to prove parts are ordered by part number.
      final items = [
        _item(
          id: '3',
          title: 'Der Schatz (3/3)',
          publishDate: DateTime(2026, 8, 3),
        ),
        _item(
          id: '1',
          title: 'Der Schatz (1/3)',
          publishDate: DateTime(2026, 8),
        ),
        _item(
          id: '2',
          title: 'Der Schatz (2/3)',
          publishDate: DateTime(2026, 8, 2),
        ),
      ];

      final grouped = groupFeaturedItems(items, 'show-1');

      expect(grouped, hasLength(1));
      final story = grouped.single;
      expect(story.isMultiPart, isTrue);
      expect(story.title, 'Der Schatz');
      expect(story.parts.map((p) => p.id), ['1', '2', '3']);
    });

    test('reports the newest part date and sorts a fresh story first', () {
      // A story whose part 1 is old but whose final part just dropped must
      // rank ahead of a standalone episode published in between.
      final story = [
        _item(id: 's1', title: 'Saga (1/2)', publishDate: DateTime(2026)),
        _item(
          id: 's2',
          title: 'Saga (2/2)',
          publishDate: DateTime(2026, 8, 10),
        ),
      ];
      final single = [
        _item(id: 'x', title: 'Einzelfolge', publishDate: DateTime(2026, 6)),
      ];

      final grouped = groupFeaturedItems([...story, ...single], 'show-1');

      final saga = grouped.firstWhere((g) => g.title == 'Saga');
      expect(
        saga.publishDate,
        DateTime(2026, 8, 10),
        reason: 'publishDate is the newest part, not the oldest',
      );
      expect(grouped.map((g) => g.title), [
        'Saga',
        'Einzelfolge',
      ], reason: 'the freshly-completed story sorts ahead of the older single');
    });

    test('carries the show title as the subtitle source', () {
      final items = [
        _item(
          id: '1',
          title: 'Folge',
          publishDate: DateTime(2026, 8),
          programSetTitle: 'Die Maus',
        ),
      ];

      final grouped = groupFeaturedItems(items, 'show-1');

      expect(grouped.single.showTitle, 'Die Maus');
    });
  });
}
