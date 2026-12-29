import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:lauschi/core/log.dart';
import 'package:lauschi/core/spotify/spotify_config.dart';
import 'package:lauschi/core/telemetry/telemetry.dart';

const _tag = 'SpotifyApi';

/// Thrown when Spotify returns a device error (404, 400 with "Device not
/// found", or 403 when the device session expired) — the SDK player
/// device_id is stale and needs re-registration.
class SpotifyDeviceNotFoundException implements Exception {
  const SpotifyDeviceNotFoundException(this.message);
  final String message;
  @override
  String toString() => 'SpotifyDeviceNotFoundException: $message';
}

/// Thrown when Spotify refuses the logged-in account.
///
/// Our Spotify app is in development mode, where only accounts added in the
/// developer dashboard can use the API.
/// See https://developer.spotify.com/documentation/web-api/concepts/quota-modes
class SpotifyAccountNotAllowedException implements Exception {
  const SpotifyAccountNotAllowedException();
  @override
  String toString() => 'SpotifyAccountNotAllowedException';
}

/// Spotify Web API client.
///
/// Handles playback control and catalog search. Token management is external —
/// call [updateToken] when the auth state changes. Set [onTokenExpired] to
/// enable automatic 401 → refresh → retry.
class SpotifyApi {
  /// [adapter] replaces the HTTP transport in tests; base URL and
  /// interceptors stay owned by this constructor either way.
  SpotifyApi({@visibleForTesting HttpClientAdapter? adapter})
    : _dio = Dio(BaseOptions(baseUrl: 'https://api.spotify.com/v1')) {
    telemetry.instrument(_dio);
    if (adapter != null) _dio.httpClientAdapter = adapter;
  }

  final Dio _dio;
  String? _accessToken;

  /// Called when a 401 is received. Should refresh the token and return
  /// the new access token, or null if refresh failed (triggers logout).
  Future<String?> Function()? onTokenExpired;

  /// Update the access token used for API calls.
  void updateToken(String token) {
    _accessToken = token;
    _dio.options.headers['Authorization'] = 'Bearer $token';
  }

  /// Remove the current token. Callers checking [hasToken] will bail
  /// before making requests, avoiding a 401 roundtrip with stale creds.
  void clearToken() {
    _accessToken = null;
    _dio.options.headers.remove('Authorization');
  }

  /// Whether we have a token set.
  bool get hasToken => _accessToken != null;

  // ---------------------------------------------------------------------------
  // Playback control
  // ---------------------------------------------------------------------------

  /// Start playback of a Spotify URI on a specific device.
  ///
  /// Track URIs use `uris`, context URIs (album/playlist) use `context_uri`.
  /// Start playback of a Spotify URI.
  ///
  /// For resume: pass [offsetUri] (track URI within context) and
  /// [positionMs] to start at a specific position.
  Future<void> play(
    String spotifyUri, {
    required String deviceId,
    String? offsetUri,
    int? positionMs,
  }) async {
    final isTrack = spotifyUri.startsWith('spotify:track:');
    final body = <String, Object>{};

    if (isTrack) {
      body['uris'] = [spotifyUri];
    } else {
      body['context_uri'] = spotifyUri;
    }

    if (offsetUri != null) {
      body['offset'] = {'uri': offsetUri};
    }
    if (positionMs != null && positionMs > 0) {
      body['position_ms'] = positionMs;
    }

    Log.info(
      _tag,
      'PUT /me/player/play',
      data: {
        'uri': spotifyUri,
        'device_id': deviceId,
        if (offsetUri != null) 'offset': offsetUri,
        if (positionMs != null) 'position_ms': '$positionMs',
      },
    );

    await _request(
      () => _dio.put<void>(
        '/me/player/play',
        queryParameters: {'device_id': deviceId},
        data: json.encode(body),
      ),
    );
  }

  /// Pause playback.
  Future<void> pause() async {
    Log.debug(_tag, 'PUT /me/player/pause');
    await _request(() => _dio.put<void>('/me/player/pause'));
  }

  /// Resume playback on a specific device.
  Future<void> resume({required String deviceId}) async {
    Log.debug(_tag, 'PUT /me/player/play (resume)');
    await _request(
      () => _dio.put<void>(
        '/me/player/play',
        queryParameters: {'device_id': deviceId},
      ),
    );
  }

  /// Skip to next track.
  Future<void> nextTrack() async {
    Log.debug(_tag, 'POST /me/player/next');
    await _request(() => _dio.post<void>('/me/player/next'));
  }

  /// Skip to previous track.
  Future<void> previousTrack() async {
    Log.debug(_tag, 'POST /me/player/previous');
    await _request(() => _dio.post<void>('/me/player/previous'));
  }

  /// Seek to position in current track.
  Future<void> seek(int positionMs) async {
    Log.debug(
      _tag,
      'PUT /me/player/seek',
      data: {'position_ms': '$positionMs'},
    );
    await _request(
      () => _dio.put<void>(
        '/me/player/seek',
        queryParameters: {'position_ms': positionMs},
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Search & catalog
  // ---------------------------------------------------------------------------

  /// Search Spotify catalog for albums.
  Future<SpotifySearchResult> searchAlbums(
    String query, {
    int limit = 20,
    int offset = 0,
  }) async {
    Log.info(_tag, 'GET /search', data: {'query': query, 'limit': '$limit'});

    final resp = await _request(
      () => _dio.get<Map<String, dynamic>>(
        '/search',
        queryParameters: {
          'q': query,
          'type': 'album',
          'market': SpotifyConfig.market,
          'limit': limit,
          'offset': offset,
        },
      ),
    );

    final albums = resp?.data?['albums'] as Map<String, dynamic>? ?? {};
    final items = (albums['items'] as List<dynamic>?) ?? [];
    final total = albums['total'] as int? ?? 0;

    return SpotifySearchResult(
      albums:
          items
              .whereType<Map<String, dynamic>>()
              .map(SpotifyAlbum.fromJson)
              .whereType<SpotifyAlbum>()
              .toList(),
      total: total,
    );
  }

  /// Search Spotify catalog for playlists.
  Future<SpotifyPlaylistSearchResult> searchPlaylists(
    String query, {
    int limit = 20,
    int offset = 0,
  }) async {
    Log.info(
      _tag,
      'GET /search (playlists)',
      data: {'query': query, 'limit': '$limit'},
    );

    final resp = await _request(
      () => _dio.get<Map<String, dynamic>>(
        '/search',
        queryParameters: {
          'q': query,
          'type': 'playlist',
          'market': SpotifyConfig.market,
          'limit': limit,
          'offset': offset,
        },
      ),
    );

    final playlists = resp?.data?['playlists'] as Map<String, dynamic>? ?? {};
    final items = (playlists['items'] as List<dynamic>?) ?? [];
    final total = playlists['total'] as int? ?? 0;

    return SpotifyPlaylistSearchResult(
      playlists:
          items
              .whereType<Map<String, dynamic>>()
              .map(SpotifyPlaylist.fromJson)
              .whereType<SpotifyPlaylist>()
              .toList(),
      total: total,
    );
  }

  /// Get every track of an album, following pagination.
  ///
  /// GET /albums/{id}/tracks returns at most 50 tracks per page; the
  /// embedded track list on GET /albums/{id} is capped the same way,
  /// so long albums (Kinderlieder compilations, box sets) need this
  /// pager to show their full track list.
  Future<List<SpotifyTrack>> getAlbumTracks(String albumId) async {
    const pageSize = 50;
    final tracks = <SpotifyTrack>[];
    var offset = 0;

    while (true) {
      Log.info(
        _tag,
        'GET /albums/$albumId/tracks',
        data: {'offset': '$offset'},
      );
      final resp = await _request(
        () => _dio.get<Map<String, dynamic>>(
          '/albums/$albumId/tracks',
          queryParameters: {
            'market': SpotifyConfig.market,
            'limit': pageSize,
            'offset': offset,
          },
        ),
      );

      final data = resp?.data;
      if (data == null) {
        // _request already exhausted its retries, so a null response here is
        // a persistent failure. Fail loudly instead of returning a truncated
        // list the caller would treat as the complete album.
        throw Exception(
          'Failed to load album $albumId tracks at offset $offset',
        );
      }
      final items = (data['items'] as List<dynamic>?) ?? [];
      tracks.addAll(
        items
            .whereType<Map<String, dynamic>>()
            .map(SpotifyTrack.fromJson)
            .whereType<SpotifyTrack>(),
      );
      if (data['next'] == null || items.isEmpty) break;
      offset += pageSize;
    }

    return tracks;
  }

  /// Get multiple albums in one request (max 20 IDs per Spotify API limit).
  ///
  /// Returns albums in the same order as [albumIds]. Missing/unavailable
  /// albums are omitted (result may be shorter than input).
  Future<List<SpotifyAlbum>> getAlbums(List<String> albumIds) async {
    if (albumIds.isEmpty) return [];
    assert(albumIds.length <= 20, 'Spotify allows max 20 IDs per request');

    Log.info(
      _tag,
      'GET /albums?ids=...',
      data: {'count': '${albumIds.length}'},
    );

    final resp = await _request(
      () => _dio.get<Map<String, dynamic>>(
        '/albums',
        queryParameters: {
          'ids': albumIds.join(','),
          'market': SpotifyConfig.market,
        },
      ),
    );

    final items = (resp?.data?['albums'] as List<dynamic>?) ?? [];
    return items
        .whereType<Map<String, dynamic>>()
        .map(SpotifyAlbum.fromJson)
        .whereType<SpotifyAlbum>()
        .toList();
  }

  /// Get playlist details including first page of tracks.
  Future<SpotifyPlaylistDetail?> getPlaylist(String playlistId) async {
    Log.info(_tag, 'GET /playlists/$playlistId');

    final resp = await _request(
      () => _dio.get<Map<String, dynamic>>(
        '/playlists/$playlistId',
        queryParameters: {
          'market': SpotifyConfig.market,
          'fields':
              'id,name,uri,description,images,'
              'owner(display_name),'
              'tracks.items(track(id,name,uri,track_number,duration_ms,artists(name))),'
              'tracks.total',
        },
      ),
    );

    if (resp?.data == null) return null;
    return SpotifyPlaylistDetail.fromJson(resp!.data!);
  }

  /// Get artist image URL. Returns the first (largest) image, or null.
  Future<String?> getArtistImage(String artistId) async {
    Log.info(_tag, 'GET /artists/$artistId (image)');

    final resp = await _request(
      () => _dio.get<Map<String, dynamic>>(
        '/artists/$artistId',
        queryParameters: {'fields': 'images'},
      ),
    );

    if (resp?.data == null) return null;
    final images = resp!.data!['images'] as List<dynamic>?;
    if (images == null || images.isEmpty) return null;
    return (images.first as Map<String, dynamic>)['url'] as String?;
  }

  // ---------------------------------------------------------------------------
  // Request wrapper with error handling
  // ---------------------------------------------------------------------------

  static const _maxRateLimitRetries = 3;

  Future<Response<T>?> _request<T>(
    Future<Response<T>> Function() fn, {
    bool isRetry = false,
    int rateLimitRetries = 0,
  }) async {
    try {
      return await fn();
    } on DioException catch (e) {
      final status = e.response?.statusCode;

      // 401 Unauthorized — token expired mid-session. Refresh and retry once.
      if (status == 401 && !isRetry && onTokenExpired != null) {
        Log.warn(_tag, 'Token expired (401), refreshing');
        final newToken = await onTokenExpired!();
        if (newToken != null) {
          updateToken(newToken);
          return await _request(fn, isRetry: true);
        }
        // Refresh failed — fall through to rethrow.
        Log.error(_tag, 'Token refresh failed, cannot retry');
      }

      if (status == 429 && rateLimitRetries < _maxRateLimitRetries) {
        final retryAfter =
            int.tryParse(e.response?.headers.value('retry-after') ?? '') ?? 1;
        Log.warn(
          _tag,
          'Rate limited, retrying',
          data: {
            'retry_after': '$retryAfter',
            'attempt': '${rateLimitRetries + 1}/$_maxRateLimitRetries',
          },
        );
        await Future<void>.delayed(Duration(seconds: retryAfter));
        return await _request(fn, rateLimitRetries: rateLimitRetries + 1);
      }

      // Connection errors (no internet, DNS failure) are transient —
      // don't spam Sentry.
      if (e.type == DioExceptionType.connectionError ||
          e.type == DioExceptionType.connectionTimeout) {
        Log.warn(_tag, 'Network unavailable');
        return null;
      }

      // 5xx server errors are transient (Spotify infra hiccups). Treat
      // them like connection errors: log and return null. Callers already
      // handle null responses gracefully.
      if (status != null && status >= 500) {
        Log.warn(_tag, 'Server error (transient)', data: {'status': '$status'});
        return null;
      }

      final body = e.response?.data;
      final message =
          body is Map ? '${(body['error'] as Map?)?['message']}' : '$body';

      if (status == 403 &&
          message.contains('not registered for this application')) {
        Log.warn(_tag, 'Account not allowed in development mode');
        throw const SpotifyAccountNotAllowedException();
      }

      Log.error(
        _tag,
        'API error',
        data: {'status': '$status', 'body': '$body'},
      );

      // Stale device_id — Spotify returns 404, sometimes 400 with
      // "Device not found", or 403 when the device session expired
      // (device is registered but Spotify's playback session moved on).
      if (status == 403 ||
          status == 404 ||
          (status == 400 &&
              message.toLowerCase().contains('device not found'))) {
        throw SpotifyDeviceNotFoundException(message);
      }

      rethrow;
    }
  }
}

// ---------------------------------------------------------------------------
// Models
// ---------------------------------------------------------------------------

class SpotifySearchResult {
  const SpotifySearchResult({required this.albums, required this.total});

  final List<SpotifyAlbum> albums;
  final int total;
}

class SpotifyAlbum {
  const SpotifyAlbum({
    required this.id,
    required this.name,
    required this.uri,
    required this.artists,
    required this.artistIds,
    required this.totalTracks,
    this.images = const [],
    this.albumType,
    this.releaseDate,
  });

  /// Parse an album, or null when a required field (id/name/uri) is
  /// missing or the wrong type, so one malformed item in a search or
  /// batch response is skipped instead of failing the whole list.
  static SpotifyAlbum? fromJson(Map<String, dynamic> json) {
    final id = json['id'];
    final name = json['name'];
    final uri = json['uri'];
    if (id is! String || name is! String || uri is! String) return null;

    final images = json['images'] as List<dynamic>? ?? [];
    final artistsRaw = json['artists'] as List<dynamic>? ?? [];
    final artistMaps = artistsRaw.whereType<Map<String, dynamic>>();

    return SpotifyAlbum(
      id: id,
      name: name,
      uri: uri,
      artists: artistMaps.map((a) => a['name']).whereType<String>().toList(),
      artistIds:
          artistMaps
              .map((a) => a['id'] as String? ?? '')
              .where((s) => s.isNotEmpty)
              .toList(),
      images:
          images
              .whereType<Map<String, dynamic>>()
              .map((i) => (url: i['url'] as String?, width: i['width'] as int?))
              .toList(),
      totalTracks: json['total_tracks'] as int? ?? 0,
      albumType: json['album_type'] as String?,
      releaseDate: json['release_date'] as String?,
    );
  }

  final String id;
  final String name;
  final String uri;
  final List<String> artists;

  /// Spotify artist IDs corresponding to [artists], same order.
  final List<String> artistIds;

  final int totalTracks;

  /// All artwork renditions Spotify returned, largest first
  /// (typically 640, 300, 64 px).
  final List<({String? url, int? width})> images;

  /// 'album', 'single', or 'compilation'.
  final String? albumType;
  final String? releaseDate;

  /// The largest artwork rendition.
  String? get imageUrl => images.isEmpty ? null : images.first.url;

  String get artistNames => artists.join(', ');
}

class SpotifyPlaylistSearchResult {
  const SpotifyPlaylistSearchResult({
    required this.playlists,
    required this.total,
  });

  final List<SpotifyPlaylist> playlists;
  final int total;
}

class SpotifyPlaylist {
  const SpotifyPlaylist({
    required this.id,
    required this.name,
    required this.uri,
    required this.ownerName,
    required this.imageUrl,
    required this.totalTracks,
  });

  /// Parse a playlist, or null when a required field (id/name/uri) is
  /// missing or the wrong type, so one malformed item in a search
  /// response is skipped instead of failing the whole list.
  static SpotifyPlaylist? fromJson(Map<String, dynamic> json) {
    final id = json['id'];
    final name = json['name'];
    final uri = json['uri'];
    if (id is! String || name is! String || uri is! String) return null;

    final images = json['images'] as List<dynamic>? ?? [];
    final owner = json['owner'] as Map<String, dynamic>? ?? {};

    return SpotifyPlaylist(
      id: id,
      name: name,
      uri: uri,
      ownerName: owner['display_name'] as String? ?? '',
      imageUrl:
          images.isNotEmpty
              ? (images.first as Map<String, dynamic>)['url'] as String?
              : null,
      totalTracks:
          (json['tracks'] as Map<String, dynamic>?)?['total'] as int? ?? 0,
    );
  }

  final String id;
  final String name;
  final String uri;
  final String ownerName;
  final String? imageUrl;
  final int totalTracks;
}

class SpotifyTrack {
  const SpotifyTrack({
    required this.id,
    required this.name,
    required this.uri,
    required this.trackNumber,
    required this.durationMs,
    this.artistNames,
  });

  /// Parse a track, or null when a required field (id/name/uri) is
  /// missing or the wrong type. Callers filter the nulls, so one
  /// malformed item in a page is skipped instead of throwing a
  /// TypeError that would take down the whole album's track list.
  static SpotifyTrack? fromJson(Map<String, dynamic> json) {
    final id = json['id'];
    final name = json['name'];
    final uri = json['uri'];
    if (id is! String || name is! String || uri is! String) return null;

    final artistsRaw = json['artists'] as List<dynamic>?;
    final artistNames = artistsRaw
        ?.whereType<Map<String, dynamic>>()
        .map((a) => a['name'])
        .whereType<String>()
        .join(', ');

    return SpotifyTrack(
      id: id,
      name: name,
      uri: uri,
      trackNumber: json['track_number'] as int? ?? 0,
      durationMs: json['duration_ms'] as int? ?? 0,
      artistNames: artistNames,
    );
  }

  final String id;
  final String name;
  final String uri;
  final int trackNumber;
  final int durationMs;
  final String? artistNames;
}

/// Full playlist detail with tracks (from GET /playlists/{id}).
class SpotifyPlaylistDetail {
  const SpotifyPlaylistDetail({
    required this.id,
    required this.name,
    required this.uri,
    required this.ownerName,
    required this.imageUrl,
    required this.totalTracks,
    required this.tracks,
  });

  /// Parse a playlist detail response, or null when a required field
  /// (id/name/uri) is missing or the wrong type, so getPlaylist
  /// reports "not found" instead of throwing.
  static SpotifyPlaylistDetail? fromJson(Map<String, dynamic> json) {
    final id = json['id'];
    final name = json['name'];
    final uri = json['uri'];
    if (id is! String || name is! String || uri is! String) return null;

    final images = json['images'] as List<dynamic>? ?? [];
    final owner = json['owner'] as Map<String, dynamic>? ?? {};
    final tracksData = json['tracks'] as Map<String, dynamic>? ?? {};
    final items = (tracksData['items'] as List<dynamic>?) ?? [];

    final tracks = <SpotifyTrack>[];
    for (final item in items.whereType<Map<String, dynamic>>()) {
      final track = item['track'] as Map<String, dynamic>?;
      final parsed = track == null ? null : SpotifyTrack.fromJson(track);
      if (parsed != null) tracks.add(parsed);
    }

    return SpotifyPlaylistDetail(
      id: id,
      name: name,
      uri: uri,
      ownerName: owner['display_name'] as String? ?? '',
      imageUrl:
          images.isNotEmpty
              ? (images.first as Map<String, dynamic>)['url'] as String?
              : null,
      totalTracks: (tracksData['total'] as int?) ?? tracks.length,
      tracks: tracks,
    );
  }

  final String id;
  final String name;
  final String uri;
  final String ownerName;
  final String? imageUrl;
  final int totalTracks;
  final List<SpotifyTrack> tracks;
}
