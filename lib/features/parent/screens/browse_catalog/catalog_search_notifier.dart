import 'package:flutter/foundation.dart';
import 'package:lauschi/core/catalog/catalog_service.dart';
import 'package:lauschi/core/catalog/catalog_source.dart';
import 'package:lauschi/core/log.dart';
import 'package:lauschi/core/providers/provider_type.dart';
import 'package:lauschi/core/spotify/spotify_api.dart';
import 'package:lauschi/core/spotify/spotify_session.dart';
import 'package:lauschi/features/parent/screens/browse_catalog/widgets/catalog_helpers.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'catalog_search_notifier.g.dart';

const _tag = 'CatalogSearch';

/// Max hero cards shown in unified search results.
const maxCatalogResults = 4;

// ── Search mode ─────────────────────────────────────────────────────────────

enum CatalogSearchMode { album, playlist }

// ── State ───────────────────────────────────────────────────────────────────

@immutable
class CatalogSearchState {
  const CatalogSearchState({
    this.searchMode = CatalogSearchMode.album,
    this.albums = const [],
    this.playlists = const [],
    this.catalogMatches = const [],
    this.heroSeries = const [],
    this.totalCatalogHits = 0,
    this.isSearching = false,
    this.hasSearched = false,
  });

  final CatalogSearchMode searchMode;
  final List<CatalogAlbumResult> albums;
  final List<SpotifyPlaylist> playlists;
  final List<CatalogMatch?> catalogMatches;
  final List<CatalogSeries> heroSeries;
  final int totalCatalogHits;
  final bool isSearching;
  final bool hasSearched;

  bool get isMusicMode => searchMode == CatalogSearchMode.playlist;

  CatalogSearchState copyWith({
    CatalogSearchMode? searchMode,
    List<CatalogAlbumResult>? albums,
    List<SpotifyPlaylist>? playlists,
    List<CatalogMatch?>? catalogMatches,
    List<CatalogSeries>? heroSeries,
    int? totalCatalogHits,
    bool? isSearching,
    bool? hasSearched,
  }) {
    return CatalogSearchState(
      searchMode: searchMode ?? this.searchMode,
      albums: albums ?? this.albums,
      playlists: playlists ?? this.playlists,
      catalogMatches: catalogMatches ?? this.catalogMatches,
      heroSeries: heroSeries ?? this.heroSeries,
      totalCatalogHits: totalCatalogHits ?? this.totalCatalogHits,
      isSearching: isSearching ?? this.isSearching,
      hasSearched: hasSearched ?? this.hasSearched,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is CatalogSearchState &&
          runtimeType == other.runtimeType &&
          searchMode == other.searchMode &&
          listEquals(albums, other.albums) &&
          listEquals(playlists, other.playlists) &&
          listEquals(catalogMatches, other.catalogMatches) &&
          listEquals(heroSeries, other.heroSeries) &&
          totalCatalogHits == other.totalCatalogHits &&
          isSearching == other.isSearching &&
          hasSearched == other.hasSearched;

  @override
  int get hashCode => Object.hash(
    searchMode,
    Object.hashAll(albums),
    Object.hashAll(playlists),
    Object.hashAll(catalogMatches),
    Object.hashAll(heroSeries),
    totalCatalogHits,
    isSearching,
    hasSearched,
  );
}

// ── Notifier ────────────────────────────────────────────────────────────────

@riverpod
class CatalogSearch extends _$CatalogSearch {
  int _generation = 0;

  @override
  CatalogSearchState build(ProviderType provider) {
    _generation = 0;
    return const CatalogSearchState();
  }

  /// Run a search: hero series from the catalog, then album search + catalog
  /// matching, and (in music mode on Spotify) playlist results.
  ///
  /// The hero series need no network, so they show right away and stay when
  /// the store request fails. Results of the search before are cleared at the
  /// same time, so they never show below series they don't belong to.
  ///
  /// Album and playlist fetches share one generation, so overlapping
  /// searches discard each other's results cleanly instead of one leaking
  /// its playlists over another's albums. [playlistSession] is only used
  /// in music mode; pass null outside Spotify.
  Future<void> search(
    String query,
    CatalogSource source, {
    SpotifySession? playlistSession,
  }) async {
    final gen = ++_generation;
    final isMusicMode = state.isMusicMode;
    CatalogSearchState withSeries(CatalogSearchState state) {
      final series =
          ref
              .read(catalogServiceProvider)
              .value
              ?.search(
                query,
                where:
                    (s) =>
                        s.isMusic == isMusicMode &&
                        s.hasCuratedAlbumsFor(source.provider),
              ) ??
          [];
      return state.copyWith(
        heroSeries: series.take(maxCatalogResults).toList(),
        totalCatalogHits: series.length,
      );
    }

    state = withSeries(
      CatalogSearchState(searchMode: state.searchMode, isSearching: true),
    );

    try {
      final albums = await source.searchAlbums(query);
      if (gen != _generation) return;

      // Read again, since the catalog may have finished loading meanwhile.
      final catalog = ref.read(catalogServiceProvider).value;
      final matches =
          catalog != null
              ? albums
                  .map(
                    (a) => catalog.match(
                      a.name,
                      albumId: a.id,
                      albumProvider: a.provider,
                    ),
                  )
                  .toList()
              : List<CatalogMatch?>.filled(albums.length, null);

      final catalogHits = matches.whereType<CatalogMatch>().length;
      Log.info(
        _tag,
        'Search',
        data: {
          'query': query,
          'results': '${albums.length}',
          'catalogHits': '$catalogHits',
        },
      );

      final indices = sortByCatalogMatch(matches, albums.length);
      final sortedAlbums = [for (final i in indices) albums[i]];
      final sortedMatches = [for (final i in indices) matches[i]];

      state = withSeries(state).copyWith(
        albums: sortedAlbums,
        catalogMatches: sortedMatches,
        hasSearched: true,
      );

      // Music mode on Spotify: append playlist results under the same
      // generation so a superseding search discards these too.
      if (isMusicMode && playlistSession != null) {
        final result = await playlistSession.api.searchPlaylists(query);
        if (gen != _generation) return;
        Log.info(
          _tag,
          'Search (playlists)',
          data: {'query': query, 'results': '${result.playlists.length}'},
        );
        state = state.copyWith(playlists: result.playlists);
      }
    } on SpotifyAccountNotAllowedException {
      // The screen tells the parent, so it's no error to report.
      rethrow;
    } on Exception catch (e) {
      Log.error(_tag, 'Search failed', exception: e);
      rethrow;
    } finally {
      // Reset the spinner for any throwable — a provider TypeError is an
      // Error, not an Exception — but only if this search still owns the
      // latest generation (a superseding search manages its own spinner).
      if (gen == _generation) {
        state = state.copyWith(isSearching: false);
      }
    }
  }

  /// Change search mode. Resets results.
  void setMode(CatalogSearchMode mode) {
    _generation++;
    state = CatalogSearchState(searchMode: mode);
  }

  /// Clear all search state.
  void reset() {
    _generation++;
    state = CatalogSearchState(searchMode: state.searchMode);
  }
}
