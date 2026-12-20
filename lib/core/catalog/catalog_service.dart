import 'dart:convert';
import 'dart:isolate';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lauschi/core/log.dart';
import 'package:lauschi/core/providers/provider_type.dart';

const _tag = 'CatalogService';

/// Content type for catalog entries and tiles.
enum ContentType {
  hoerspiel('hoerspiel'),
  music('music');

  const ContentType(this.value);

  final String value;

  /// Parse from a string (e.g. from the catalog or DB). Defaults to hoerspiel.
  static ContentType fromString(String? value) => switch (value) {
    'music' => ContentType.music,
    'audiobook' || 'hoerspiel' || null => ContentType.hoerspiel,
    _ => ContentType.hoerspiel,
  };
}

/// A pre-validated album entry in the catalog.
///
/// Provider-agnostic: stores the album ID and which provider it belongs to.
/// The same series may have albums from multiple providers (Spotify, Apple Music).
class CatalogAlbum {
  const CatalogAlbum({
    required this.id,
    required this.provider,
    required this.title,
    this.episode,
    this.releaseDate,
  });

  /// Provider-specific album ID.
  final String id;

  /// Which provider this album belongs to.
  final ProviderType provider;

  final String title;
  final int? episode;

  /// Release date as shipped by the pipeline (ISO `YYYY-MM-DD`). Null for
  /// entries curated before the field existed.
  final String? releaseDate;

  /// Whether the album is out on [now]. A pre-release is curated and
  /// indexed like any other album but hidden from listings until its
  /// date, so it appears on its own without a catalog update. A missing
  /// or unparseable date (Apple Music sometimes ships a bare year) is
  /// ambiguous and never hides an album.
  bool isAvailableOn(DateTime now) {
    final date = releaseDate;
    if (date == null) return true;
    final parsed = DateTime.tryParse(date);
    if (parsed == null) return true;
    final today = DateTime(now.year, now.month, now.day);
    return !parsed.isAfter(today);
  }

  /// Full provider URI for DB storage (e.g. 'spotify:album:abc123').
  String get uri => provider.albumUri(id);
}

/// A single known Hörspiel series from the bundled catalog.
class CatalogSeries {
  const CatalogSeries({
    required this.id,
    required this.title,
    required this.aliases,
    required this.spotifyArtistIds,
    this.appleMusicArtistIds = const [],
    this.coverUrl,
    this.albums = const [],
    this.appleMusicAlbums = const [],
    this.contentType = ContentType.hoerspiel,
  });

  final String id;
  final String title;

  /// Content type: hoerspiel (default) or music.
  /// Used to filter the curated grid between Hörspiele and Musik tabs.
  final ContentType contentType;

  /// Whether this is a music artist (not a Hörspiel series).
  bool get isMusic => contentType == ContentType.music;
  final List<String> aliases;

  /// Spotify artist IDs whose albums belong to this series.
  /// Used by tile-edit and detail screens (not by the matcher).
  final List<String> spotifyArtistIds;

  /// Apple Music artist IDs whose albums belong to this series.
  /// Parsed from the catalog but not yet consumed by the app: the
  /// cover picker's artist-portrait rail is Spotify-only because
  /// Apple Music search results carry no artist ids to store.
  final List<String> appleMusicArtistIds;

  /// Curated cover image URL for this series.
  /// Typically the Spotify artist image or a hand-picked cover.
  final String? coverUrl;

  /// Pre-validated Spotify album list with episode numbers.
  /// Empty for series that haven't been fully curated yet.
  final List<CatalogAlbum> albums;

  /// Pre-validated Apple Music album list with episode numbers.
  final List<CatalogAlbum> appleMusicAlbums;

  /// Whether this series has curated albums for any provider.
  bool get hasCuratedAlbums => albums.isNotEmpty || appleMusicAlbums.isNotEmpty;

  /// Curated albums for a provider that are out on [now] (defaults to
  /// today). Pre-releases stay in [albums] for the id index but are not
  /// listed until their release date.
  List<CatalogAlbum> albumsForProvider(ProviderType provider, {DateTime? now}) {
    final all = switch (provider) {
      ProviderType.spotify => albums,
      ProviderType.appleMusic => appleMusicAlbums,
      _ => const <CatalogAlbum>[],
    };
    final at = now ?? DateTime.now();
    return all.where((a) => a.isAvailableOn(at)).toList();
  }

  /// Whether this series has curated albums for a specific provider.
  bool hasCuratedAlbumsFor(ProviderType provider) =>
      albumsForProvider(provider).isNotEmpty;
}

/// Result when a catalog match is found.
class CatalogMatch {
  const CatalogMatch({
    required this.series,
    this.episodeNumber,
    this.otherSeries = const [],
  });

  /// The series the album is attributed to: the first in series.json that
  /// ships it.
  final CatalogSeries series;

  /// Further series that ship the album. A collaboration album ships under
  /// every credited music artist.
  final List<CatalogSeries> otherSeries;

  /// [series] followed by [otherSeries].
  List<CatalogSeries> get allSeries => [series, ...otherSeries];

  /// Whether a series titled [seriesTitle] ships the album.
  bool shipsIn(String seriesTitle) =>
      allSeries.any((s) => s.title == seriesTitle);

  /// The curated episode number from series.json, or null when the
  /// curated album carries none (music, films, specials).
  final int? episodeNumber;
}

/// Loads and provides the DACH Hörspiel series catalog from bundled assets.
///
/// The catalog is heuristic — used to suggest group assignments when adding
/// cards. It is not a sync mechanism; episode lists may be incomplete.
class CatalogService {
  CatalogService._(this._series) : _albumIndex = _buildAlbumIndex(_series);

  final List<CatalogSeries> _series;

  /// Fast lookup from a provider+album_id to the series that ship it, each
  /// with its curated album record, in series.json order. Built once at load
  /// time from every series's curated album list (both Spotify and Apple
  /// Music). Key format: ``'${provider.value}:${album_id}'``.
  ///
  /// When a discovered album's id is in the catalog, the lookup is O(1).
  /// Carrying the album (not just the series) is what lets [match] return
  /// the curated episode number instead of re-deriving one.
  ///
  /// A collaboration album ships under every credited music artist, so an
  /// id can have several series. Any other shared id is curation bleed,
  /// which [findSharedAlbumIds] detects and [load] logs.
  final Map<String, List<_IndexedAlbum>> _albumIndex;

  /// The [_albumIndex] key for a provider+album id pair.
  static String _albumKey(ProviderType provider, String id) =>
      '${provider.value}:$id';

  static Map<String, List<_IndexedAlbum>> _buildAlbumIndex(
    List<CatalogSeries> series,
  ) {
    final out = <String, List<_IndexedAlbum>>{};
    for (final s in series) {
      for (final a in [...s.albums, ...s.appleMusicAlbums]) {
        (out[_albumKey(a.provider, a.id)] ??= []).add(_IndexedAlbum(s, a));
      }
    }
    return out;
  }

  /// Number of known series.
  int get seriesCount => _series.length;

  /// Number of catalog-known albums across all series and providers.
  int get albumCount => _albumIndex.length;

  /// Load the catalog from the bundled series.json asset.
  static Future<CatalogService> load() async {
    // The bytes, not loadString: that keeps the decoded 2.8 MB string cached
    // for the app's lifetime and decodes it on an isolate of its own first.
    final bytes = await rootBundle.load('assets/catalog/series.json');
    // Decoding the document and building every series takes tens of
    // milliseconds on a desktop and more on a phone. On the UI isolate that
    // would jank the first frames of the kid home screen on every cold
    // start, because the startup episode reconcile forces this load during
    // launch.
    final result = await Isolate.run(
      () => parseCatalog(
        utf8.decode(
          bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes),
        ),
      ),
    );

    for (final error in result.errors) {
      Log.error(_tag, 'Skipped malformed series entry', data: {'entry': error});
    }

    final parsed = result.series;
    final shared = result.sharedAlbumIds;
    if (shared.isNotEmpty) {
      Log.warn(
        _tag,
        'Album ids shared by series that are not all music artists',
        data: {
          'count': '${shared.length}',
          'sample': shared.entries
              .take(3)
              .map((e) => '${e.key}=${e.value.join('/')}')
              .join(', '),
        },
      );
    }
    final curated = parsed.where((s) => s.hasCuratedAlbums).length;
    final service = CatalogService._(parsed);
    Log.info(
      _tag,
      'Catalog loaded',
      data: {
        'series': '${parsed.length}',
        'curated': '$curated',
        'albums': '${service.albumCount}',
      },
    );

    return service;
  }

  /// Parse the series.json document. Pure computation: no I/O and no
  /// logging, so it can run on a background isolate. Also computes the
  /// cross-series shared album ids there, so [load] only logs them.
  ///
  /// A malformed series entry is skipped and reported in `errors`
  /// instead of failing the parse: one bad row must not take down
  /// badges, browse, and reconcile for the other ~270 series. A
  /// document that is not valid JSON at all still throws.
  static ({
    List<CatalogSeries> series,
    List<String> errors,
    Map<String, List<String>> sharedAlbumIds,
  })
  parseCatalog(String raw) {
    final doc = jsonDecode(raw) as Map<String, dynamic>;
    final seriesList = doc['series'] as List<dynamic>;

    final parsed = <CatalogSeries>[];
    final errors = <String>[];
    for (final (index, entry) in seriesList.indexed) {
      try {
        parsed.add(_parseSeries(entry as Map<String, dynamic>));
        // Cast failures throw TypeError — an Error, not an Exception —
        // and a bad entry of any shape must be skipped, not crash the
        // parse of every other series.
        // ignore: avoid_catches_without_on_clauses
      } catch (e) {
        final id = entry is Map<String, dynamic> ? entry['id'] : null;
        errors.add('series[$index] (id: ${id ?? 'unknown'}): $e');
      }
    }
    return (
      series: parsed,
      errors: errors,
      sharedAlbumIds: findSharedAlbumIds(parsed),
    );
  }

  /// Album ids curated under more than one series where not all of them
  /// are music artists, keyed by ``'<provider>:<album_id>'`` with the owning
  /// series ids as value.
  ///
  /// A collaboration album ships under every credited music artist. Any
  /// other shared id is a curation bug, a Hörspiel crossover curated into
  /// both series say, and puts the kid's episode into the wrong tile.
  static Map<String, List<String>> findSharedAlbumIds(
    List<CatalogSeries> series,
  ) {
    final owners = <String, List<CatalogSeries>>{};
    for (final s in series) {
      for (final a in [...s.albums, ...s.appleMusicAlbums]) {
        (owners[_albumKey(a.provider, a.id)] ??= []).add(s);
      }
    }
    return {
      for (final e in owners.entries)
        if (e.value.length > 1 && !e.value.every((s) => s.isMusic))
          e.key: [for (final s in e.value) s.id],
    };
  }

  static List<String> _stringList(Object? list) => [
    for (final item in (list as List<dynamic>?) ?? const []) item as String,
  ];

  static List<CatalogAlbum> _albumList(Object? list, ProviderType provider) => [
    for (final album in (list as List<dynamic>?) ?? const [])
      _album(album as Map<String, dynamic>, provider),
  ];

  static CatalogAlbum _album(Map<String, dynamic> map, ProviderType provider) =>
      CatalogAlbum(
        id: map['id'] as String,
        provider: provider,
        title: map['title'] as String,
        episode: map['episode'] as int?,
        releaseDate: map['release_date'] as String?,
      );

  static CatalogSeries _parseSeries(Map<String, dynamic> map) {
    // Per-provider identifiers come from the `providers:` map.
    final providersMap = map['providers'] as Map<String, dynamic>?;
    final spotifyMap = providersMap?['spotify'] as Map<String, dynamic>?;
    final appleMusicMap = providersMap?['apple_music'] as Map<String, dynamic>?;

    return CatalogSeries(
      id: map['id'] as String,
      title: map['title'] as String,
      aliases: _stringList(map['aliases']),
      spotifyArtistIds: _stringList(spotifyMap?['artist_ids']),
      appleMusicArtistIds: _stringList(appleMusicMap?['artist_ids']),
      coverUrl: map['cover_url'] as String?,
      contentType: ContentType.fromString(map['content_type'] as String?),
      albums: _albumList(spotifyMap?['albums'], ProviderType.spotify),
      appleMusicAlbums: _albumList(
        appleMusicMap?['albums'],
        ProviderType.appleMusic,
      ),
    );
  }

  /// Look up a discovered album in the catalog by its provider+id.
  ///
  /// Returns the owning series and the curated episode number if the
  /// album_id is in our curated catalog. Returns null otherwise — we don't
  /// fall back to fuzzy keyword/artist heuristics, which historically
  /// produced false positives (a search for "blaze" being tagged as
  /// Encanto because both albums shared the phrase "Das Original-Hörspiel"
  /// in their titles). A clean contract: in the catalog → identified;
  /// not in the catalog → no badge.
  ///
  /// Coverage of new releases / under-discovered albums is intentionally
  /// left to the planned subscription/refresh feature, which can detect
  /// genuinely new albums without guessing at series membership.
  CatalogMatch? match(
    String title, {
    required String albumId,
    required ProviderType albumProvider,
  }) {
    final hits = _albumIndex[_albumKey(albumProvider, albumId)];
    if (hits == null) {
      Log.debug(_tag, 'No match', data: {'title': title, 'albumId': albumId});
      return null;
    }
    final hit = hits.first;
    Log.debug(
      _tag,
      'Matched',
      data: {
        'title': title,
        'series': hit.series.id,
        'albumId': albumId,
        'episode': '${hit.album.episode}',
      },
    );
    // The curated number, never a fresh derivation. It was produced by the
    // Python pipeline, audited and drift-checked; a regex over a mutable
    // provider title is strictly weaker (see docs/catalog-episode-numbers.md).
    return CatalogMatch(
      series: hit.series,
      episodeNumber: hit.album.episode,
      otherSeries: [for (final other in hits.skip(1)) other.series],
    );
  }

  /// The curated album record for a provider id, or null if the catalog
  /// does not know it.
  ///
  /// Exposed so callers can read the curated episode number without
  /// pretending to match a title, which [match] needs only for its log
  /// line.
  CatalogAlbum? curatedAlbum(
    String albumId, {
    required ProviderType provider,
  }) => _albumIndex[_albumKey(provider, albumId)]?.first.album;

  /// All series sorted alphabetically — for UI display.
  List<CatalogSeries> get all => List.unmodifiable(_series);

  /// Search series by title or alias (local, instant). Returns matches
  /// sorted by relevance: exact title prefix first, then contains-matches
  /// against title or aliases.
  List<CatalogSeries> search(String query) {
    if (query.isEmpty) return [];
    final q = query.toLowerCase();
    final titlePrefixMatches = <CatalogSeries>[];
    final substringMatches = <CatalogSeries>[];
    for (final s in _series) {
      if (s.title.toLowerCase().startsWith(q)) {
        titlePrefixMatches.add(s);
      } else if (s.title.toLowerCase().contains(q) ||
          s.aliases.any((a) => a.toLowerCase().contains(q))) {
        substringMatches.add(s);
      }
    }
    final results = [...titlePrefixMatches, ...substringMatches];
    Log.debug(
      _tag,
      'Search',
      data: {'query': query, 'results': '${results.length}'},
    );
    return results;
  }
}

// ---------------------------------------------------------------------------
// Provider
// ---------------------------------------------------------------------------

/// A curated album together with the series that owns it.
class _IndexedAlbum {
  const _IndexedAlbum(this.series, this.album);

  final CatalogSeries series;
  final CatalogAlbum album;
}

/// Loaded catalog service. Null while loading; the app can handle the
/// loading state gracefully (catalog match is optional, never blocking).
final catalogServiceProvider = FutureProvider<CatalogService>(
  (ref) => CatalogService.load(),
);
