import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lauschi/core/catalog/catalog_service.dart';
import 'package:lauschi/core/database/app_database.dart';
import 'package:lauschi/core/database/listening_repository.dart';
import 'package:lauschi/core/database/tables.dart' show cardOrder;
import 'package:lauschi/core/database/tile_repository.dart' show TileSnapshot;
import 'package:lauschi/core/log.dart';
import 'package:lauschi/core/providers/provider_type.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:uuid/uuid.dart';

part 'tile_item_repository.g.dart';

const _uuid = Uuid();
const _tag = 'TileItemRepo';

/// CRUD operations for tile items (DB table: `cards`).
class TileItemRepository {
  TileItemRepository(this._db);

  final AppDatabase _db;

  /// Watch all items in [cardOrder].
  Stream<List<TileItem>> watchAll() {
    return (_db.select(_db.cards)..orderBy(cardOrder())).watch();
  }

  /// Get all items in [cardOrder].
  Future<List<TileItem>> getAll() {
    return (_db.select(_db.cards)..orderBy(cardOrder())).get();
  }

  /// Get a single item by ID.
  Future<TileItem?> getById(String id) {
    return (_db.select(_db.cards)
      ..where((t) => t.id.equals(id))).getSingleOrNull();
  }

  /// Watch a single item by ID. Emits null if the row is missing
  /// (e.g. after delete). Used by the parent item-edit screen so its
  /// title/cover fields stay in sync with concurrent writes.
  Stream<TileItem?> watchById(String id) {
    return (_db.select(_db.cards)
      ..where((t) => t.id.equals(id))).watchSingleOrNull();
  }

  /// Update an item's editable metadata (custom title / cover URL).
  ///
  /// Uses [Value.absent] semantics: omitting a parameter leaves the
  /// column untouched, while passing `null` (via the dedicated `clear*`
  /// flags) wipes the override and restores the original title/cover.
  Future<void> updateMeta({
    required String id,
    String? customTitle,
    bool clearCustomTitle = false,
    String? coverUrl,
    bool clearCoverUrl = false,
  }) async {
    await (_db.update(_db.cards)..where((t) => t.id.equals(id))).write(
      CardsCompanion(
        customTitle:
            clearCustomTitle
                ? const Value(null)
                : customTitle != null
                ? Value(customTitle)
                : const Value.absent(),
        coverUrl:
            clearCoverUrl
                ? const Value(null)
                : coverUrl != null
                ? Value(coverUrl)
                : const Value.absent(),
      ),
    );
    Log.info(_tag, 'Item meta updated', data: {'id': id});
  }

  /// Insert a new item. Returns the generated ID.
  ///
  /// The provider column derives from the [providerUri] prefix
  /// (e.g. 'apple_music:album:123' → apple_music), so the two can
  /// never disagree. Throws [ArgumentError] on unknown prefixes.
  Future<String> insert({
    required String title,
    required String providerUri,
    required String cardType,
    String? coverUrl,
    List<String>? spotifyArtistIds,
    int totalTracks = 0,
  }) async {
    final provider = ProviderType.fromUri(providerUri);
    final id = _uuid.v4();

    await _db
        .into(_db.cards)
        .insert(
          CardsCompanion.insert(
            id: id,
            title: title,
            cardType: cardType,
            providerUri: providerUri,
            coverUrl: Value(coverUrl),
            provider: Value(provider.value),
            spotifyArtistIds:
                spotifyArtistIds != null && spotifyArtistIds.isNotEmpty
                    ? Value(spotifyArtistIds.join(','))
                    : const Value(null),
            totalTracks: Value(totalTracks),
          ),
        );

    Log.info(_tag, 'Item added', data: {'title': title, 'provider': provider});
    return id;
  }

  /// Insert an item only if the providerUri doesn't already exist.
  /// Returns the ID (existing or new).
  ///
  /// Runs in a transaction so concurrent calls (double-tap on an add
  /// button) serialize instead of both passing the existence check.
  Future<String> insertIfAbsent({
    required String title,
    required String providerUri,
    required String cardType,
    String? coverUrl,
    List<String>? spotifyArtistIds,
    int totalTracks = 0,
  }) {
    return _db.transaction(() async {
      final existing = await getByProviderUri(providerUri);
      if (existing != null) return existing.id;

      return await insert(
        title: title,
        providerUri: providerUri,
        cardType: cardType,
        coverUrl: coverUrl,
        spotifyArtistIds: spotifyArtistIds,
        totalTracks: totalTracks,
      );
    });
  }

  /// Update sort order for multiple items.
  Future<void> reorder(List<String> idsInOrder) async {
    await _db.transaction(() async {
      for (var i = 0; i < idsInOrder.length; i++) {
        await (_db.update(_db.cards)..where(
          (t) => t.id.equals(idsInOrder[i]),
        )).write(CardsCompanion(sortOrder: Value(i)));
      }
    });
    Log.debug(_tag, 'Items reordered', data: {'count': '${idsInOrder.length}'});
  }

  /// Find an item by its provider URI.
  ///
  /// The providerUri index is not unique; installs that raced the add
  /// flow before [insertIfAbsent] became transactional can hold
  /// duplicate rows. Picking one row keeps lookups working for them.
  Future<TileItem?> getByProviderUri(String uri) {
    return (_db.select(_db.cards)
          ..where((t) => t.providerUri.equals(uri))
          ..limit(1))
        .getSingleOrNull();
  }

  /// Delete an item by ID.
  Future<TileSnapshot> delete(String id) {
    return _db.transaction(() async {
      final item = await getById(id);
      await ListeningRepository(_db).handOverWeiter(id);
      await (_db.delete(_db.cards)..where((t) => t.id.equals(id))).go();
      Log.info(_tag, 'Item deleted', data: {'id': id});
      return TileSnapshot(items: [if (item != null) item]);
    });
  }

  /// Mark an item as unavailable (content removed or license expired).
  Future<void> markUnavailable(String id) async {
    await (_db.update(_db.cards)..where(
      (t) => t.id.equals(id),
    )).write(CardsCompanion(markedUnavailable: Value(DateTime.now())));
    Log.info(_tag, 'Item marked unavailable', data: {'id': id});
  }

  /// Clear the unavailable flag (content is back), with the [audioUrl] it
  /// is back at when that moved.
  Future<void> clearUnavailable(String id, {String? audioUrl}) async {
    await (_db.update(_db.cards)..where((t) => t.id.equals(id))).write(
      CardsCompanion(
        markedUnavailable: const Value(null),
        audioUrl: audioUrl != null ? Value(audioUrl) : const Value.absent(),
      ),
    );
    Log.info(_tag, 'Item availability restored', data: {'id': id});
  }

  /// Get all items marked unavailable, optionally filtered to those
  /// marked more than [olderThan] ago (for recheck scheduling).
  Future<List<TileItem>> getUnavailable({Duration? olderThan}) {
    final query = _db.select(_db.cards)
      ..where((t) => t.markedUnavailable.isNotNull());
    if (olderThan != null) {
      final cutoff = DateTime.now().subtract(olderThan);
      query.where((t) => t.markedUnavailable.isSmallerThanValue(cutoff));
    }
    return query.get();
  }

  /// Delete all items.
  Future<void> deleteAll() async {
    await _db.delete(_db.cards).go();
  }

  /// Delete all items in a tile.
  Future<TileSnapshot> deleteByTile(String tileId) async {
    final items =
        await (_db.select(_db.cards)
          ..where((t) => t.groupId.equals(tileId))).get();
    await (_db.delete(_db.cards)..where((t) => t.groupId.equals(tileId))).go();
    Log.info(
      _tag,
      'Deleted items by tile',
      data: {'tileId': tileId, 'count': '${items.length}'},
    );
    return TileSnapshot(items: items);
  }

  /// Assign an item to a tile, optionally setting its episode number.
  ///
  /// Omitting [episodeNumber] leaves the stored number untouched, so a card
  /// moved between tiles keeps its place in the run. It is never used to
  /// clear a number; [removeFromTile] does that when unassigning.
  Future<void> assignToTile({
    required String itemId,
    required String tileId,
    int? episodeNumber,
  }) async {
    await _db.transaction(() async {
      final item = await getById(itemId);
      if (item?.groupId != tileId) {
        await ListeningRepository(_db).handOverWeiter(itemId);
      }
      await (_db.update(_db.cards)..where((t) => t.id.equals(itemId))).write(
        CardsCompanion(
          groupId: Value(tileId),
          episodeNumber:
              episodeNumber != null
                  ? Value(episodeNumber)
                  : const Value.absent(),
        ),
      );
    });
    Log.info(
      _tag,
      'Item assigned to tile',
      data: {
        'itemId': itemId,
        'tileId': tileId,
        if (episodeNumber != null) 'episode': episodeNumber,
      },
    );
  }

  /// Remove an item from its tile.
  Future<TileSnapshot> removeFromTile(String itemId) {
    return _db.transaction(() async {
      final item = await getById(itemId);
      await ListeningRepository(_db).handOverWeiter(itemId);
      await (_db.update(_db.cards)..where((t) => t.id.equals(itemId))).write(
        const CardsCompanion(
          groupId: Value(null),
          episodeNumber: Value(null),
          sortOrder: Value(null),
        ),
      );
      Log.info(_tag, 'Item removed from tile', data: {'itemId': itemId});
      return TileSnapshot(items: [if (item != null) item]);
    });
  }

  /// Adopt the catalog's episode numbers for items whose stored number
  /// disagrees. Returns how many rows changed.
  ///
  /// Episode numbers are facts about an album, derived once in the
  /// curation pipeline (docs/catalog-episode-numbers.md), so a stored
  /// number that differs is stale. Running this whenever the catalog and
  /// database are both available repairs installs that predate the app
  /// reading curated numbers, and keeps repairing them as the catalog is
  /// corrected — the 2026-07 Hui Buh re-labelling moved all six of that
  /// series' episodes, and existing tiles would otherwise keep the wrong
  /// numbers indefinitely.
  ///
  /// Only the episode number column is written. A parent's manual ordering
  /// lives in sortOrder and is never touched. Albums the catalog does not
  /// know, including everything from ARD, are left exactly as they are.
  Future<int> reconcileEpisodeNumbers(CatalogService catalog) async {
    // Read and write in one transaction: the pass runs fire-and-forget
    // at app start while the parent may be editing, and a card deleted
    // or removed from its tile between a separate select and the update
    // would get a stale number written back.
    final (changed, scanned) = await _db.transaction(() async {
      final items = await _db.select(_db.cards).get();
      var changed = 0;
      for (final item in items) {
        // tryFromUri skips rows with unexpected URIs instead of
        // aborting the pass at app start.
        final provider = ProviderType.tryFromUri(item.providerUri);
        // Only these two providers have catalog-backed episode numbers.
        if (provider != ProviderType.spotify &&
            provider != ProviderType.appleMusic) {
          continue;
        }
        final albumId = ProviderType.extractId(item.providerUri);
        if (albumId == null) continue;

        final album = catalog.curatedAlbum(albumId, provider: provider!);
        if (album == null) continue; // not curated: nothing authoritative
        if (album.episode == item.episodeNumber) continue;

        // album.episode may be null: the catalog is authoritative even when
        // it assigns no number, so an album reclassified as a compilation
        // clears the stored number and sorts as bonus content instead of
        // keeping a now-stale one.
        await (_db.update(_db.cards)..where(
          (t) => t.id.equals(item.id),
        )).write(CardsCompanion(episodeNumber: Value(album.episode)));
        changed++;
      }
      return (changed, items.length);
    });

    if (changed > 0) {
      Log.info(
        _tag,
        'Episode numbers reconciled with the catalog',
        data: {'changed': '$changed', 'scanned': '$scanned'},
      );
    }
    return changed;
  }

  /// Set ARD fields after an item's initial insert (audio URL, duration,
  /// expiry, publish date, part, story) along with its tile. Internal to
  /// [insertArdEpisode], which is the only caller.
  Future<void> _updateArdFields({
    required String itemId,
    String? audioUrl,
    int? durationMs,
    DateTime? availableUntil,
    DateTime? publishedAt,
    int? partNumber,
    String? storyId,
    String? tileId,
  }) async {
    await (_db.update(_db.cards)..where((t) => t.id.equals(itemId))).write(
      CardsCompanion(
        publishedAt:
            publishedAt != null ? Value(publishedAt) : const Value.absent(),
        partNumber:
            partNumber != null ? Value(partNumber) : const Value.absent(),
        storyId: storyId != null ? Value(storyId) : const Value.absent(),
        audioUrl: audioUrl != null ? Value(audioUrl) : const Value.absent(),
        durationMs:
            durationMs != null ? Value(durationMs) : const Value.absent(),
        availableUntil:
            availableUntil != null
                ? Value(availableUntil)
                : const Value.absent(),
        groupId: tileId != null ? Value(tileId) : const Value.absent(),
      ),
    );
  }

  /// Insert an ARD Sounds episode as an item in a single transaction.
  ///
  /// Combines insertIfAbsent + _updateArdFields atomically — if either
  /// step fails, neither is committed.
  Future<String> insertArdEpisode({
    required String title,
    required String providerUri,
    required String audioUrl,
    String? coverUrl,
    int? durationMs,
    DateTime? availableUntil,
    DateTime? publishedAt,
    int? partNumber,
    String? storyId,
    String? tileId,
  }) {
    return _db.transaction(() async {
      final id = await insertIfAbsent(
        title: title,
        providerUri: providerUri,
        cardType: 'episode',
        coverUrl: coverUrl,
      );
      await _updateArdFields(
        itemId: id,
        audioUrl: audioUrl,
        durationMs: durationMs,
        availableUntil: availableUntil,
        publishedAt: publishedAt,
        partNumber: partNumber,
        storyId: storyId,
        tileId: tileId,
      );
      return id;
    });
  }

  /// ARD Sounds items without a publish date: the ones added before the
  /// app stored it (schema 15).
  Future<List<TileItem>> getArdItemsWithoutPublishDate() {
    return (_db.select(_db.cards)..where(
      (t) =>
          t.provider.equals(ProviderType.ardAudiothek.value) &
          t.publishedAt.isNull(),
    )).get();
  }

  /// All ARD Sounds items.
  Future<List<TileItem>> getArdItems() {
    return (_db.select(_db.cards)
      ..where((t) => t.provider.equals(ProviderType.ardAudiothek.value))).get();
  }

  /// Store the multi-part stories items belong to, keyed by item id.
  Future<void> setStoryIds(Map<String, String> storyIdsByItemId) {
    return _db.batch((batch) {
      for (final MapEntry(key: id, value: storyId)
          in storyIdsByItemId.entries) {
        batch.update(
          _db.cards,
          CardsCompanion(storyId: Value(storyId)),
          where: (t) => t.id.equals(id),
        );
      }
    });
  }

  /// Store publish dates, keyed by item id.
  Future<void> setPublishDates(Map<String, DateTime> datesByItemId) {
    return _db.batch((batch) {
      for (final MapEntry(key: id, value: date) in datesByItemId.entries) {
        batch.update(
          _db.cards,
          CardsCompanion(publishedAt: Value(date)),
          where: (t) => t.id.equals(id),
        );
      }
    });
  }

  /// Set totalTracks for an item (used by data migration backfill).
  Future<void> updateTotalTracks({
    required String itemId,
    required int totalTracks,
  }) async {
    await (_db.update(_db.cards)..where(
      (t) => t.id.equals(itemId),
    )).write(CardsCompanion(totalTracks: Value(totalTracks)));
  }

  /// Get ungrouped items as a one-shot fetch.
  Future<List<TileItem>> getUngrouped() {
    return (_db.select(_db.cards)
          ..where((t) => t.groupId.isNull())
          ..orderBy(cardOrder(withEpisodeNumber: false)))
        .get();
  }

  /// Watch ungrouped items (top-level items on kid home).
  Stream<List<TileItem>> watchUngrouped() {
    return (_db.select(_db.cards)
          ..where((t) => t.groupId.isNull())
          ..orderBy(cardOrder(withEpisodeNumber: false)))
        .watch();
  }
}

@Riverpod(keepAlive: true)
TileItemRepository tileItemRepository(Ref ref) {
  return TileItemRepository(ref.watch(appDatabaseProvider));
}

/// Stream of all tile items, ordered by sortOrder.
final allTileItemsProvider = StreamProvider<List<TileItem>>((ref) {
  return ref.watch(tileItemRepositoryProvider).watchAll();
});

/// Stream of ungrouped items (top-level, not in any tile).
final ungroupedItemsProvider = StreamProvider<List<TileItem>>((ref) {
  return ref.watch(tileItemRepositoryProvider).watchUngrouped();
});

/// Stream of a single item by ID — emits null if the row is missing.
final tileItemByIdProvider = StreamProvider.family<TileItem?, String>((
  ref,
  itemId,
) {
  return ref.watch(tileItemRepositoryProvider).watchById(itemId);
});

/// Whether the item is confirmed unavailable.
///
/// Only checks the `markedUnavailable` runtime flag, NOT `availableUntil`.
/// ARD's `endDate` (stored as `availableUntil`) is an editorial broadcast
/// window, not content removal. Audio URLs remain on CDN well past endDate.
/// Use `markedUnavailable` for confirmed removal (set on playback failure).
bool isItemUnavailable(TileItem item) => item.markedUnavailable != null;

/// Computes per-tile progress from a list of items.
///
/// Pure function for testability. Excludes unavailable items and handles
/// playlist track counting. Called by [tileProgressProvider].
Map<String, ({int total, int heard})> computeTileProgress(
  List<TileItem> items,
) {
  final result = <String, ({int total, int heard})>{};
  for (final item in items) {
    final tid = item.groupId;
    if (tid == null) continue;
    // Unavailable items still register their tile with a zero contribution:
    // a tile whose items are all unavailable keeps a (total: 0) entry,
    // which is how the kid grid tells "broken" from "empty".
    result[tid] ??= (total: 0, heard: 0);
    if (isItemUnavailable(item)) continue;
    final prev = result[tid]!;
    // For playlists, use the playlist's track count as the display total
    // instead of counting the playlist itself as 1 item. A tile with one
    // 59-track playlist should show "59 Titel", not "1 Folge".
    final itemCount =
        item.cardType == 'playlist' && item.totalTracks > 1
            ? item.totalTracks
            : 1;
    // heard counts in the same unit as total: a finished playlist
    // contributes all its tracks, otherwise the tile's progress bar
    // tops out at 1/trackCount.
    result[tid] = (
      total: prev.total + itemCount,
      heard: prev.heard + (item.isHeard ? itemCount : 0),
    );
  }
  return result;
}

/// Whether a tile's [computeTileProgress] entry means "has items, all
/// confirmed unavailable". The kid grid marks such tiles with a cross
/// instead of hiding them: a tile that silently vanishes confuses kids
/// more than one that is visibly broken.
bool isTileFullyUnavailable(({int total, int heard})? stats) =>
    stats != null && stats.total == 0;

/// How far into [card] its resume point is, 0.0–1.0. Zero without one.
///
/// Uses the time into the whole item when the player recorded it.
/// Resume points saved before that only know the track number, and
/// count the tracks before the current one as heard.
double albumProgress(TileItem card) {
  if (card.durationMs > 0 && card.lastElapsedMs > 0) {
    return (card.lastElapsedMs / card.durationMs).clamp(0.0, 1.0);
  }
  if (card.totalTracks > 1 && card.lastTrackNumber > 1) {
    return ((card.lastTrackNumber - 1) / card.totalTracks).clamp(0.0, 1.0);
  }
  if (card.durationMs > 0 && card.lastPositionMs > 0) {
    return (card.lastPositionMs / card.durationMs).clamp(0.0, 1.0);
  }
  return 0;
}

/// Per-tile item counts and heard progress, derived from allTileItemsProvider.
/// Avoids N+1 queries when rendering the kid home grid.
/// Excludes unavailable items so kids see accurate episode counts.
final tileProgressProvider = Provider<Map<String, ({int total, int heard})>>((
  ref,
) {
  final items = ref.watch(allTileItemsProvider).value ?? [];
  return computeTileProgress(items);
});

/// Set of provider URIs already in the collection.
///
/// Reactive — updates automatically when items are added or removed from
/// any screen. Replaces manual _existingUris bookkeeping in browse screens.
final existingItemUrisProvider = Provider<Set<String>>((ref) {
  final items = ref.watch(allTileItemsProvider).value ?? [];
  return items.map((i) => i.providerUri).toSet();
});

/// Provider URIs of the items in one tile.
final itemUrisInTileProvider = Provider.autoDispose.family<Set<String>, String>(
  (ref, tileId) {
    final items = ref.watch(allTileItemsProvider).value ?? [];
    return {
      for (final item in items)
        if (item.groupId == tileId) item.providerUri,
    };
  },
);

/// Run [TileItemRepository.reconcileEpisodeNumbers] as a fire-and-forget
/// startup pass.
///
/// Failures are logged, never thrown: an error escaping an unawaited
/// call would surface as an unhandled exception at app start, and the
/// pass simply reruns on the next launch. Same contract as
/// runDataMigrations and recheckArdAvailability.
Future<void> reconcileEpisodeNumbersAtStartup({
  required Future<CatalogService> catalog,
  required TileItemRepository items,
}) async {
  try {
    await items.reconcileEpisodeNumbers(await catalog);
    // A TypeError from a catastrophic catalog parse is an Error, not an
    // Exception, and must not escape a fire-and-forget call either.
    // ignore: avoid_catches_without_on_clauses
  } catch (e) {
    Log.error(_tag, 'Episode reconcile failed', exception: e);
  }
}
