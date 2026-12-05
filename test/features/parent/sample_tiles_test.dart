import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lauschi/core/apple_music/apple_music_api.dart';
import 'package:lauschi/core/ard/ard_api.dart';
import 'package:lauschi/core/ard/ard_models.dart';
import 'package:lauschi/core/catalog/catalog_service.dart';
import 'package:lauschi/core/catalog/catalog_source.dart';
import 'package:lauschi/core/database/app_database.dart';
import 'package:lauschi/core/database/content_importer.dart';
import 'package:lauschi/core/database/tile_item_repository.dart';
import 'package:lauschi/core/database/tile_repository.dart';
import 'package:lauschi/core/providers/provider_type.dart';
import 'package:lauschi/features/parent/sample_tiles.dart';

import '../../helpers/fake_http_adapter.dart';

/// Answers cover lookups with a made-up URL per album.
class _FakeCatalogSource extends CatalogSource {
  @override
  ProviderType get provider => sampleTilesProvider;

  @override
  Future<List<CatalogAlbumResult>> searchAlbums(String query) async => [];

  @override
  Future<List<CatalogTrackResult>> getAlbumTracks(String albumId) async => [];

  @override
  Future<Map<String, String>> getAlbumCovers(
    List<String> albumIds, {
    int size = 300,
  }) async => {for (final id in albumIds) id: 'https://covers/$id.jpg'};
}

/// Three shows that run on, two episodes each, the second on a next page.
class _FakeArdApi extends ArdApi {
  static const titles = {
    '25705746': 'Ohrenbär',
    '7244594': 'Betthupferl',
    '23667030': 'Unser Sandmännchen',
  };

  @override
  Future<ArdProgramSet?> getProgramSet(String id) async => ArdProgramSet(
    id: id,
    title: titles[id]!,
    showType: ArdProgramSet.infiniteSeries,
  );

  @override
  Future<ArdItemPage> getItems({
    required String programSetId,
    int first = 50,
    String? after,
    bool publishedOnly = true,
  }) async {
    final n = after == null ? 1 : 2;
    return ArdItemPage(
      items: [
        ArdItem(
          id: '$programSetId-$n',
          title: 'Folge $n',
          titleClean: 'Folge $n',
          duration: 600,
          publishDate: DateTime(2026, 11, n),
          programSetTitle: titles[programSetId],
          audios: [
            ArdAudio(
              url: 'https://cdn/$programSetId/$n.mp3',
              mimeType: 'audio/mpeg',
            ),
          ],
        ),
      ],
      hasNextPage: after == null,
      endCursor: after == null ? 'next' : null,
    );
  }
}

void main() {
  late CatalogService catalog;
  late AppDatabase db;
  late TileRepository tiles;
  late TileItemRepository items;
  late ProviderContainer container;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    catalog = await CatalogService.load();
  });

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    tiles = TileRepository(db);
    items = TileItemRepository(db);
    container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWithValue(db),
        tileRepositoryProvider.overrideWithValue(tiles),
        tileItemRepositoryProvider.overrideWithValue(items),
        ardApiProvider.overrideWithValue(_FakeArdApi()),
      ],
    );
  });

  tearDown(() async {
    container.dispose();
    await db.close();
  });

  Future<void> load() => loadSampleTiles(
    catalog: catalog,
    source: _FakeCatalogSource(),
    ard: _FakeArdApi(),
    importer: container.read(contentImporterProvider.notifier),
    tiles: tiles,
  );

  CatalogSeries series(String id) => catalog.all.firstWhere((s) => s.id == id);

  /// Tile titles, a folder as its children's titles joined by " + ".
  Future<List<String>> titles(Iterable<Tile> list) async => [
    for (final tile in list)
      if (await tiles.hasChildren(tile.id))
        [
          for (final child in await tiles.getChildren(tile.id)) child.title,
        ].join(' + ')
      else
        tile.title,
  ];

  test('the home screen shows the screenshot tiles in order', () async {
    await load();

    expect(await titles(await tiles.getAll()), [
      'Bibi Blocksberg',
      'Benjamin Blümchen',
      'Die drei ??? Kids',
      'Bibi und Tina',
      'Peppa Pig Hörspiele',
      'Conni',
      'Rolf Zuckowski + Simone Sommerland, Karsten Glück & die Kita-Frösche + DIKKA',
      'Ohrenbär',
      'Betthupferl + Unser Sandmännchen',
      'Pettersson und Findus',
    ]);
  });

  test(
    'every series holds all its albums, with the screenshot cover',
    () async {
      await load();

      for (final id in sampleSeriesIds) {
        final albums = series(id).albumsForProvider(sampleTilesProvider);
        final tile = await tiles.findByTitle(series(id).title);
        expect(await tiles.itemCount(tile!.id), albums.length, reason: id);
        final coverAlbum = sampleCoverAlbumIds[id] ?? albums.first.id;
        expect(tile.coverUrl, 'https://covers/$coverAlbum.jpg', reason: id);
      }
    },
  );

  test('ARD shows hold every page and play latest first', () async {
    await load();

    for (final title in _FakeArdApi.titles.values) {
      final tile = await tiles.findByTitle(title);
      expect(await tiles.itemCount(tile!.id), 2, reason: title);
      expect(tile.latestFirst, isTrue, reason: title);
    }
  });

  test('reads the covers with the published developer token', () async {
    final apple = FakeHttpAdapter(
      (_) => {
        'data': [
          {
            'id': '1442553086',
            'attributes': {
              'artwork': {'url': 'https://art/{w}x{h}bb.jpg'},
            },
          },
        ],
      },
    );

    final source = await sampleTilesSource(
      developerToken: () async => 'server-token',
      api: AppleMusicApi(adapter: apple),
    );

    expect(await source.getAlbumCovers(['1442553086', 'gone']), {
      '1442553086': 'https://art/300x300bb.jpg',
    });
    final request = apple.requests.single;
    expect(request.headers['Authorization'], 'Bearer server-token');
    expect(request.uri.path, '/v1/catalog/de/albums');
  });

  test('refuses an app that already has tiles', () async {
    await tiles.insert(title: 'Eigene Kachel');

    await expectLater(load(), throwsStateError);
    expect(await titles(await tiles.getAll()), ['Eigene Kachel']);
  });
}
