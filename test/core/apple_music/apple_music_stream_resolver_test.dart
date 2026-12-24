import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lauschi/core/apple_music/apple_music_stream_resolver.dart';

/// Serves a scripted sequence of (status, body) responses, one per call,
/// recording how many requests were made. A non-2xx status makes Dio
/// throw a DioException, the way a real 5xx/timeout would.
class _SeqAdapter implements HttpClientAdapter {
  _SeqAdapter(this.steps, {this.contentType = Headers.jsonContentType});

  final List<({int status, Map<String, dynamic> body})> steps;
  final String contentType;
  final requests = <RequestOptions>[];
  int get calls => requests.length;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final step = steps[calls < steps.length ? calls : steps.length - 1];
    requests.add(options);
    return ResponseBody.fromString(
      jsonEncode(step.body),
      step.status,
      headers: {
        Headers.contentTypeHeader: [contentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

AppleMusicStreamResolver _resolverWith(_SeqAdapter adapter) =>
    AppleMusicStreamResolver(adapter: adapter)
      ..configure(developerToken: 'dev', musicUserToken: 'user');

final _validStream = {
  'songList': [
    {
      'hls-key-server-url': 'https://license',
      'assets': [
        {'flavor': '28:ctrp256', 'URL': 'https://hls'},
      ],
    },
  ],
};

({int status, Map<String, dynamic> body}) _failure(String code) => (
  status: 200,
  body: {
    'failureType': code,
    'customerMessage': 'MZCommerce.ExpiredPasswordTokenNoDialog_message',
  },
);

void main() {
  group('AppleMusicStreamResolver.resolveStream', () {
    test('a JSON body sent as octet-stream still resolves', () async {
      // Apple's webPlayback answers 200 with the JSON body but a
      // Content-Type of application/octet-stream (seen 2026-10-04). Dio
      // only decodes JSON content types, so a Map-typed request failed
      // its cast and every Apple Music track stopped resolving.
      final adapter = _SeqAdapter([
        (status: 200, body: _validStream),
      ], contentType: 'application/octet-stream');

      final result = await _resolverWith(adapter).resolveStream('song-1');

      expect(result, isNotNull);
      expect(result!.hlsUrl, 'https://hls');
      expect(result.licenseUrl, 'https://license');
    });

    test('a permanent failure does not retry', () async {
      // No songs is a permanent result, not a transient blip. Retrying
      // it just burns a second and an extra round-trip on the playback
      // hot path before failing.
      final adapter = _SeqAdapter([
        (status: 200, body: {'songList': <dynamic>[]}),
      ]);

      final result = await _resolverWith(adapter).resolveStream('song-1');

      expect(result, isNull);
      expect(adapter.calls, 1, reason: 'permanent failure must not retry');
    });

    test('a transient 5xx retries once then succeeds', () async {
      final adapter = _SeqAdapter([
        (status: 503, body: <String, dynamic>{}),
        (status: 200, body: _validStream),
      ]);

      final result = await _resolverWith(adapter).resolveStream('song-1');

      expect(result, isNotNull);
      expect(result!.hlsUrl, 'https://hls');
      expect(adapter.calls, 2, reason: 'a 5xx is transient and retries once');
    });

    test('an account that is not authorized needs a new login', () async {
      final adapter = _SeqAdapter([_failure('2002')]);

      await expectLater(
        _resolverWith(adapter).resolveStream('song-1'),
        throwsA(isA<AppleMusicAuthExpiredException>()),
      );
      expect(adapter.calls, 1);
    });

    test('an expired token is renewed and the song plays', () async {
      final adapter = _SeqAdapter([
        _failure('2034'),
        (status: 200, body: {'music-token': 'renewed'}),
        (status: 200, body: _validStream),
      ]);
      final renewed = <String>[];
      final resolver = _resolverWith(adapter)..onTokenRenewed = renewed.add;

      final result = await resolver.resolveStream('song-1');

      expect(result!.hlsUrl, 'https://hls');
      expect(result.musicUserToken, 'renewed');
      expect(renewed, ['renewed']);
      final [_, renewal, retry] = adapter.requests;
      expect(renewal.uri.path, endsWith('/renewMusicToken'));
      expect(renewal.headers['X-Apple-Music-User-Token'], 'user');
      expect(retry.headers['Media-User-Token'], 'renewed');
    });

    for (final (reason, answers) in [
      ('Apple refuses to renew it', [(status: 401, body: <String, dynamic>{})]),
      ('Apple sends no token', [(status: 200, body: <String, dynamic>{})]),
      (
        'the renewed token is expired too',
        [
          (status: 200, body: <String, dynamic>{'music-token': 'renewed'}),
          _failure('2034'),
        ],
      ),
    ]) {
      test('an expired token needs a new login when $reason', () async {
        final adapter = _SeqAdapter([_failure('2034'), ...answers]);

        await expectLater(
          _resolverWith(adapter).resolveStream('song-1'),
          throwsA(isA<AppleMusicAuthExpiredException>()),
        );
        expect(adapter.calls, 1 + answers.length);
      });
    }

    test('a renewal that fails for the moment keeps the login', () async {
      final adapter = _SeqAdapter([
        _failure('2034'),
        (status: 503, body: <String, dynamic>{}),
      ]);

      // Both tries end in a 5xx, which says nothing about the login.
      final result = await _resolverWith(adapter).resolveStream('song-1');

      expect(result, isNull);
    });

    test(
      'a non-auth failureType is not misread as expiry from its text',
      () async {
        // The dropped English substring checks used to throw on any message
        // containing "authenticate". A non-auth failureType must now resolve
        // to null (generic failure), not a spurious auth-expiry.
        final adapter = _SeqAdapter([
          (
            status: 200,
            body: {
              // Content unavailable.
              'failureType': '3076',
              'customerMessage': 'Please authenticate again',
            },
          ),
        ]);

        final result = await _resolverWith(adapter).resolveStream('song-1');

        expect(result, isNull);
      },
    );
  });
}
