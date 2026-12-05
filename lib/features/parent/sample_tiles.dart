import 'package:lauschi/core/apple_music/apple_music_api.dart';
import 'package:lauschi/core/apple_music/apple_music_catalog_source.dart';
import 'package:lauschi/core/apple_music/apple_music_developer_token.dart';
import 'package:lauschi/core/ard/ard_api.dart';
import 'package:lauschi/core/catalog/catalog_service.dart';
import 'package:lauschi/core/catalog/catalog_source.dart';
import 'package:lauschi/core/database/content_importer.dart';
import 'package:lauschi/core/database/tile_repository.dart';
import 'package:lauschi/core/providers/provider_type.dart';
import 'package:lauschi/features/parent/screens/browse_catalog/widgets/catalog_helpers.dart';

/// Catalog series of the sample tiles, in the order they're added.
const sampleSeriesIds = [
  'bibi_blocksberg',
  'benjamin_bluemchen',
  'die_drei_fragezeichen_kids',
  'bibi_und_tina',
  'peppa_pig_hoerspiele',
  'conni',
  'pettersson_und_findus',
  'rolf_zuckowski',
  'simone_sommerland',
  'dikka',
];

/// Albums whose cover a series tile shows, where the catalog's first album
/// isn't the one the store screenshots show.
const sampleCoverAlbumIds = {
  'rolf_zuckowski': '1442553086', // Elbkinder
  'simone_sommerland': '1504807967', // Die 30 besten Mitmachlieder
};

/// ARD Sounds shows of the sample tiles: Ohrenbär, Betthupferl and Unser
/// Sandmännchen.
const sampleArdShowIds = ['25705746', '7244594', '23667030'];

/// The provider the sample series come from. The store screenshots show
/// Apple Music, the provider the store builds ship with.
const sampleTilesProvider = ProviderType.appleMusic;

/// The Apple Music catalog the sample tiles' covers come from.
///
/// Covers only need the developer token the lauschi server publishes, so
/// loading works without signing in to Apple Music, on a simulator too.
/// The storefront is German, like the store listing.
Future<CatalogSource> sampleTilesSource({
  Future<String> Function()? developerToken,
  AppleMusicApi? api,
}) async {
  final token = await (developerToken ?? AppleMusicDeveloperToken().current)();
  return AppleMusicCatalogSource(
    (api ?? AppleMusicApi())
      ..configure(developerToken: token, storefront: 'de'),
  );
}

/// Fills an empty app with the tiles the store screenshots show, so
/// screenshots on every device show the same content.
///
/// It adds every [sampleSeriesIds] album on [source]'s provider and every
/// episode of the [sampleArdShowIds], through the same [importer] a parent
/// adds content with. Then it groups the music artists in one folder and
/// the bedtime shows in another, and orders the home screen.
///
/// Throws a [StateError] when the app already has tiles, since the
/// folders and the order only work out from an empty start.
Future<void> loadSampleTiles({
  required CatalogService catalog,
  required CatalogSource source,
  required ArdApi ard,
  required ContentImporter importer,
  required TileRepository tiles,
  void Function(String status)? onStatus,
}) async {
  if ((await tiles.getAllFlat()).isNotEmpty) {
    throw StateError('Sample tiles need an app without tiles');
  }

  for (final id in sampleSeriesIds) {
    final series = catalog.all.firstWhere((s) => s.id == id);
    onStatus?.call('Lade ${series.title}…');
    final albumIds = [
      for (final album in series.albumsForProvider(source.provider)) album.id,
    ];
    final covers = await source.getAlbumCovers(albumIds);
    await importer.importToGroup(
      groupTitle: series.title,
      groupCoverUrl:
          covers[sampleCoverAlbumIds[id]] ??
          albumIds.map((albumId) => covers[albumId]).nonNulls.firstOrNull,
      cards: catalogSeriesCards(series, source.provider, albumIds, covers),
    );
  }

  final shows = <String>[];
  for (final id in sampleArdShowIds) {
    final show = await ard.getProgramSet(id);
    if (show == null) throw StateError('ARD show $id not found');
    onStatus?.call('Lade ${show.title}…');
    final page = await ard.getItems(programSetId: id);
    final result = await importer.importArdShow(
      showId: id,
      showTitle: show.title,
      showImageUrl: show.imageUrl,
      loadedItems: page.items,
      hasMorePages: page.hasNextPage,
      endCursor: page.endCursor,
      latestFirst: show.playsLatestFirst,
    );
    if (result is ImportFailed) throw StateError(result.message);
    shows.add(show.title);
  }

  onStatus?.call('Sortiere Kacheln…');
  final ids = {for (final tile in await tiles.getAll()) tile.title: tile.id};
  String seriesTile(String seriesId) =>
      ids[catalog.all.firstWhere((s) => s.id == seriesId).title]!;
  final [ohrenbaer, betthupferl, sandmaennchen] = [
    for (final title in shows) ids[title]!,
  ];

  final music = await tiles.createFolderFromDrag(
    draggedId: seriesTile('simone_sommerland'),
    targetId: seriesTile('rolf_zuckowski'),
  );
  await tiles.nestInto(childId: seriesTile('dikka'), parentId: music);
  final bedtime = await tiles.createFolderFromDrag(
    draggedId: sandmaennchen,
    targetId: betthupferl,
  );

  await tiles.reorder([
    for (final id in sampleSeriesIds.take(6)) seriesTile(id),
    music,
    ohrenbaer,
    bedtime,
    seriesTile('pettersson_und_findus'),
  ]);
}
