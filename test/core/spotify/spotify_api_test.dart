import 'package:flutter_test/flutter_test.dart';
import 'package:lauschi/core/spotify/spotify_api.dart';

import '../../helpers/fake_http_adapter.dart';

SpotifyApi _apiWith(FakeHttpAdapter adapter) =>
    SpotifyApi(adapter: adapter)..updateToken('test-token');

Map<String, dynamic> _track(int n) => {
  'id': 'track-$n',
  'name': 'Track $n',
  'uri': 'spotify:track:track-$n',
  'track_number': n,
  'duration_ms': 60000,
  'artists': [
    {'id': 'artist-1', 'name': 'Artist'},
  ],
};

void main() {
  group('SpotifyApi.getAlbumTracks', () {
    test('follows pagination past 50 tracks', () async {
      // A 70-track Kinderlieder compilation: two pages of 50 + 20.
      final adapter = FakeHttpAdapter((options) {
        expect(options.path, '/albums/album-1/tracks');
        final offset = options.queryParameters['offset']! as int;
        final isLast = offset >= 50;
        return {
          'items': [
            for (var n = offset + 1; n <= (isLast ? 70 : 50); n++) _track(n),
          ],
          'next': isLast ? null : 'https://api.spotify.com/v1/next-page',
        };
      });

      final tracks = await _apiWith(adapter).getAlbumTracks('album-1');

      expect(tracks, hasLength(70));
      expect(tracks.first.name, 'Track 1');
      expect(tracks.last.name, 'Track 70');
      expect(adapter.requests.map((r) => r.queryParameters['offset']), [
        0,
        50,
      ], reason: 'exactly one follow-up page request');
    });

    test('single page needs one request', () async {
      final adapter = FakeHttpAdapter(
        (_) => {
          'items': [_track(1), _track(2)],
          'next': null,
        },
      );

      final tracks = await _apiWith(adapter).getAlbumTracks('album-1');

      expect(tracks, hasLength(2));
      expect(adapter.requests, hasLength(1));
    });

    test('skips a malformed track instead of losing the whole page', () async {
      // A single track object missing its required "name" is an Error
      // (TypeError) when cast, not an Exception. If it escaped the parse
      // it would take down the entire album's track list and leave the
      // detail sheet spinning. One bad item must be skipped, not fatal.
      final adapter = FakeHttpAdapter(
        (_) => {
          'items': [
            _track(1),
            {
              'id': 'track-2',
              // no 'name'
              'uri': 'spotify:track:track-2',
              'track_number': 2,
              'duration_ms': 60000,
            },
            _track(3),
          ],
          'next': null,
        },
      );

      final tracks = await _apiWith(adapter).getAlbumTracks('album-1');

      expect(tracks.map((t) => t.id), [
        'track-1',
        'track-3',
      ], reason: 'the malformed track is skipped, the good ones survive');
    });
  });

  group('SpotifyApi.searchAlbums', () {
    test(
      'skips a malformed album instead of failing the whole search',
      () async {
        // One album object missing its "name" must not take down the
        // parent's browse grid: skip it, keep the rest.
        final adapter = FakeHttpAdapter(
          (_) => {
            'albums': {
              'items': [
                {
                  'id': 'album-1',
                  'name': 'Bibi Blocksberg',
                  'uri': 'spotify:album:album-1',
                  'artists': [
                    {'id': 'artist-1', 'name': 'Kiddinx'},
                  ],
                  'total_tracks': 12,
                },
                {
                  'id': 'album-2',
                  // no 'name'
                  'uri': 'spotify:album:album-2',
                  'artists': <dynamic>[],
                  'total_tracks': 8,
                },
              ],
              'total': 2,
            },
          },
        );

        final result = await _apiWith(adapter).searchAlbums('bibi');

        expect(result.albums.map((a) => a.id), ['album-1']);
      },
    );
  });

  group('SpotifyApi refused with 403', () {
    Future<void> search(Object body) => _apiWith(
      FakeHttpAdapter((_) => body, statusCode: 403),
    ).searchAlbums('bibi');

    const notRegistered =
        'The user is not registered for this application. Please check your '
        'settings on https://developer.spotify.com/dashboard';

    for (final (shape, body) in <(String, Object)>[
      ('plain text', notRegistered),
      (
        'JSON',
        {
          'error': {'status': 403, 'message': notRegistered},
        },
      ),
    ]) {
      test('tells an account that is not allowed, sent as $shape', () async {
        await expectLater(
          search(body),
          throwsA(isA<SpotifyAccountNotAllowedException>()),
        );
      });
    }

    test('is a lost device for any other reason', () async {
      await expectLater(
        search({
          'error': {'status': 403, 'message': 'Restriction violated'},
        }),
        throwsA(isA<SpotifyDeviceNotFoundException>()),
      );
    });
  });

  group('SpotifyAlbum artwork', () {
    test('imageUrl is the largest rendition', () {
      const album = SpotifyAlbum(
        id: 'a',
        name: 'A',
        uri: 'spotify:album:a',
        artists: ['X'],
        artistIds: ['x'],
        totalTracks: 1,
        images: [
          (url: 'https://img/640', width: 640),
          (url: 'https://img/300', width: 300),
        ],
      );
      expect(album.imageUrl, 'https://img/640');
    });

    test('imageUrl is null without renditions', () {
      const album = SpotifyAlbum(
        id: 'a',
        name: 'A',
        uri: 'spotify:album:a',
        artists: ['X'],
        artistIds: ['x'],
        totalTracks: 1,
      );
      expect(album.imageUrl, isNull);
    });
  });
}
