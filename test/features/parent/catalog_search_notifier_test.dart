import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:lauschi/core/catalog/catalog_service.dart';
import 'package:lauschi/core/catalog/catalog_source.dart';
import 'package:lauschi/core/providers/provider_type.dart';
import 'package:lauschi/features/parent/screens/browse_catalog/catalog_search_notifier.dart';

// ── Fakes ───────────────────────────────────────────────────────────────────

class _FakeSource implements CatalogSource {
  _FakeSource({this.albums = const [], this.delay});

  final List<CatalogAlbumResult> albums;
  final Duration? delay;
  int searchCount = 0;

  @override
  ProviderType get provider => ProviderType.spotify;

  @override
  Future<List<CatalogAlbumResult>> searchAlbums(String query) async {
    searchCount++;
    if (delay != null) await Future<void>.delayed(delay!);
    return albums;
  }

  @override
  Future<List<CatalogTrackResult>> getAlbumTracks(String albumId) async => [];

  @override
  Future<Map<String, String>> getAlbumCovers(
    List<String> albumIds, {
    int size = 300,
  }) async => {};

  @override
  void cancelCover(String albumId) {}
}

class _AppleMusicSource extends _FakeSource {
  @override
  ProviderType get provider => ProviderType.appleMusic;
}

/// Answers when the test completes [answer], like a slow store.
class _WaitingSource extends _FakeSource {
  final answer = Completer<List<CatalogAlbumResult>>();

  @override
  Future<List<CatalogAlbumResult>> searchAlbums(String query) => answer.future;
}

class _FailingSource extends _FakeSource {
  @override
  Future<List<CatalogAlbumResult>> searchAlbums(String query) {
    throw Exception('network error');
  }
}

class _ErrorSource extends _FakeSource {
  @override
  Future<List<CatalogAlbumResult>> searchAlbums(String query) {
    // An Error, not an Exception — the class a provider TypeError falls in.
    throw ArgumentError('bad cast');
  }
}

CatalogAlbumResult _album(String id, {String name = 'Album'}) =>
    CatalogAlbumResult(
      id: id,
      name: name,
      artistName: 'Artist',
      artistIds: const [],
      provider: ProviderType.spotify,
    );

// ── Helpers ─────────────────────────────────────────────────────────────────

/// Create a container with a listener that keeps the search provider alive
/// (prevents auto-dispose). Optionally override catalogServiceProvider.
({ProviderContainer container, List<CatalogSearchState> states}) setup({
  List<Override> overrides = const [],
  ProviderType provider = ProviderType.spotify,
}) {
  final container = ProviderContainer(overrides: overrides);
  final states = <CatalogSearchState>[];
  container.listen(
    catalogSearchProvider(provider),
    (_, next) => states.add(next),
  );
  return (container: container, states: states);
}

// ── Tests ───────────────────────────────────────────────────────────────────

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('CatalogSearchState', () {
    test('defaults are sensible', () {
      const s = CatalogSearchState();
      expect(s.searchMode, CatalogSearchMode.album);
      expect(s.albums, isEmpty);
      expect(s.playlists, isEmpty);
      expect(s.catalogMatches, isEmpty);
      expect(s.heroSeries, isEmpty);
      expect(s.totalCatalogHits, 0);
      expect(s.isSearching, isFalse);
      expect(s.hasSearched, isFalse);
      expect(s.isMusicMode, isFalse);
    });

    test('isMusicMode reflects playlist search mode', () {
      const s = CatalogSearchState(searchMode: CatalogSearchMode.playlist);
      expect(s.isMusicMode, isTrue);
    });

    test('copyWith preserves unchanged fields', () {
      final albums = [_album('a1')];
      final s = CatalogSearchState(albums: albums, isSearching: true);
      final s2 = s.copyWith(isSearching: false);
      expect(s2.albums, same(albums));
      expect(s2.isSearching, isFalse);
    });

    test('equality compares scalar fields', () {
      const a = CatalogSearchState(isSearching: true, totalCatalogHits: 5);
      const b = CatalogSearchState(isSearching: true, totalCatalogHits: 5);
      expect(a, equals(b));
      expect(a.hashCode, equals(b.hashCode));
    });

    test('different states are not equal', () {
      const a = CatalogSearchState(isSearching: true);
      const b = CatalogSearchState();
      expect(a, isNot(equals(b)));
    });

    test('equality on lists uses content, not identity', () {
      const matches = [null, null];
      const a = CatalogSearchState(catalogMatches: matches);
      final b = CatalogSearchState(catalogMatches: List.of(matches));
      expect(a, equals(b));
    });
  });

  group('CatalogSearch.search', () {
    late ProviderContainer container;
    tearDown(() => container.dispose());

    test('sets isSearching then hasSearched on completion', () async {
      final s = setup();
      container = s.container;
      final notifier = container.read(
        catalogSearchProvider(ProviderType.spotify).notifier,
      );

      await notifier.search('test', _FakeSource(albums: [_album('a1')]));

      expect(s.states.length, greaterThanOrEqualTo(2));
      expect(s.states.first.isSearching, isTrue);
      expect(s.states.last.isSearching, isFalse);
      expect(s.states.last.hasSearched, isTrue);
      expect(s.states.last.albums, hasLength(1));
    });

    test('produces null matches when catalog not loaded', () async {
      final s = setup();
      container = s.container;
      final notifier = container.read(
        catalogSearchProvider(ProviderType.spotify).notifier,
      );

      await notifier.search(
        'test',
        _FakeSource(albums: [_album('a1'), _album('a2')]),
      );

      final state = container.read(catalogSearchProvider(ProviderType.spotify));
      expect(state.albums, hasLength(2));
      expect(state.catalogMatches, hasLength(2));
      expect(
        state.catalogMatches.every((m) => m == null),
        isTrue,
        reason: 'no catalog loaded, all matches should be null',
      );
      expect(state.heroSeries, isEmpty);
    });

    test('matches albums against real catalog', () async {
      final catalog = await CatalogService.load();
      final s = setup(
        overrides: [
          catalogServiceProvider.overrideWithValue(AsyncData(catalog)),
        ],
      );
      container = s.container;

      final notifier = container.read(
        catalogSearchProvider(ProviderType.spotify).notifier,
      );

      // Real curated Spotify album ID: Yakari Folge 1.
      final source = _FakeSource(
        albums: [
          _album('25u9Clfj4qnEJD3jjxOwPR', name: 'Yakari Folge 1'),
          _album('not-in-catalog', name: 'Random Album'),
        ],
      );

      await notifier.search('yakari', source);

      final state = container.read(catalogSearchProvider(ProviderType.spotify));

      final matchedCount = state.catalogMatches.where((m) => m != null).length;
      expect(matchedCount, 1, reason: 'Yakari album matched, random did not');

      expect(
        state.catalogMatches.first,
        isNotNull,
        reason: 'matched album sorted to front',
      );
      expect(state.catalogMatches.last, isNull);

      expect(
        state.heroSeries.any((s) => s.id == 'yakari'),
        isTrue,
        reason: 'Yakari should appear in hero series',
      );
    });

    test('clears previous playlists on album search', () async {
      final s = setup();
      container = s.container;
      final notifier = container.read(
        catalogSearchProvider(ProviderType.spotify).notifier,
      );

      await notifier.search('test', _FakeSource(albums: [_album('a1')]));

      final state = container.read(catalogSearchProvider(ProviderType.spotify));
      expect(state.playlists, isEmpty);
    });

    test('rethrows on search failure and resets isSearching', () async {
      final s = setup();
      container = s.container;
      final notifier = container.read(
        catalogSearchProvider(ProviderType.spotify).notifier,
      );

      await expectLater(
        notifier.search('boom', _FailingSource()),
        throwsA(isA<Exception>()),
      );

      final state = container.read(catalogSearchProvider(ProviderType.spotify));
      expect(state.isSearching, isFalse, reason: 'reset after error');
      expect(state.hasSearched, isFalse, reason: 'never completed');
    });

    test('resets isSearching even when the source throws an Error', () async {
      // A provider TypeError from an unexpected cast is an Error, not an
      // Exception, so the `on Exception` catch never fires. The spinner
      // must still reset (via finally), not spin forever.
      final s = setup();
      container = s.container;
      final notifier = container.read(
        catalogSearchProvider(ProviderType.spotify).notifier,
      );

      await expectLater(
        notifier.search('boom', _ErrorSource()),
        throwsA(isA<Error>()),
      );

      final state = container.read(catalogSearchProvider(ProviderType.spotify));
      expect(
        state.isSearching,
        isFalse,
        reason: 'finally resets the spinner for an Error too',
      );
    });
  });

  group('series cards while the store is searching', () {
    late CatalogService catalog;
    late ProviderContainer container;

    setUpAll(() async => catalog = await CatalogService.load());

    setUp(() {
      container =
          setup(
            overrides: [
              catalogServiceProvider.overrideWithValue(AsyncData(catalog)),
            ],
          ).container;
    });
    tearDown(() => container.dispose());

    CatalogSearch notifier() =>
        container.read(catalogSearchProvider(ProviderType.spotify).notifier);
    CatalogSearchState state() =>
        container.read(catalogSearchProvider(ProviderType.spotify));

    test('show before the store answers', () async {
      final source = _WaitingSource();
      final search = notifier().search('yakari', source);

      expect(state().heroSeries.first.id, 'yakari');
      expect(state().totalCatalogHits, greaterThan(0));
      expect(state().isSearching, isTrue);

      source.answer.complete([_album('a1')]);
      await search;

      expect(state().heroSeries.first.id, 'yakari');
      expect(state().albums, hasLength(1));
      expect(state().isSearching, isFalse);
    });

    test('stay when the store fails', () async {
      await expectLater(
        notifier().search('yakari', _FailingSource()),
        throwsA(isA<Exception>()),
      );

      expect(state().heroSeries.first.id, 'yakari');
      expect(state().isSearching, isFalse);
    });

    test('never show next to the albums of the search before', () async {
      await notifier().search('conni', _FakeSource(albums: [_album('a1')]));

      final source = _WaitingSource();
      final search = notifier().search('yakari', source);

      expect(state().heroSeries.first.id, 'yakari');
      expect(state().albums, isEmpty);
      expect(state().catalogMatches, isEmpty);

      source.answer.complete([]);
      await search;
    });

    test('a failed search does not claim there were no results', () async {
      await notifier().search('conni', _FakeSource(albums: [_album('a1')]));

      await expectLater(
        notifier().search('xyznonexistent123', _FailingSource()),
        throwsA(isA<Exception>()),
      );

      expect(state().albums, isEmpty);
      expect(state().hasSearched, isFalse);
    });

    test('belong to the latest search', () async {
      final slow = _WaitingSource();
      final first = notifier().search('conni', slow);
      await notifier().search('yakari', _FakeSource(albums: [_album('new')]));

      slow.answer.complete([_album('old')]);
      await first;

      expect(state().heroSeries.first.id, 'yakari');
      expect(state().albums.single.id, 'new');
    });

    test('forgive a typo that matches a series the store lacks', () async {
      // "lili" is the start of Liliane Susewind, which is only on Spotify.
      final apple = catalogSearchProvider(ProviderType.appleMusic);
      container.listen(apple, (_, _) {});
      await container.read(apple.notifier).search('lili', _AppleMusicSource());

      expect(container.read(apple).heroSeries.first.id, 'hexe_lilli');
    });

    test('show up when the catalog loads after the search started', () async {
      final loading = Completer<CatalogService>();
      final late =
          setup(
            overrides: [
              catalogServiceProvider.overrideWith((ref) => loading.future),
            ],
          ).container;
      addTearDown(late.dispose);
      late.listen(catalogServiceProvider, (_, _) {});
      final yakari = catalog.all.firstWhere((s) => s.id == 'yakari');
      final source = _WaitingSource();
      final search = late
          .read(catalogSearchProvider(ProviderType.spotify).notifier)
          .search('yakari', source);

      loading.complete(catalog);
      await late.read(catalogServiceProvider.future);
      source.answer.complete([
        _album(yakari.albumsForProvider(ProviderType.spotify).first.id),
      ]);
      await search;

      final result = late.read(catalogSearchProvider(ProviderType.spotify));
      expect(result.heroSeries.first.id, 'yakari');
      expect(result.catalogMatches.single?.series.id, 'yakari');
    });

    test('keep Hörspiele and music apart', () async {
      final search = notifier()..setMode(CatalogSearchMode.playlist);
      await search.search('senta', _FakeSource());

      expect(state().searchMode, CatalogSearchMode.playlist);
      expect(state().heroSeries, isNotEmpty);
      expect(state().heroSeries.every((s) => s.isMusic), isTrue);
    });
  });

  group('CatalogSearch.setMode', () {
    late ProviderContainer container;
    tearDown(() => container.dispose());

    test('resets all results and sets new mode', () async {
      final s = setup();
      container = s.container;
      final notifier = container.read(
        catalogSearchProvider(ProviderType.spotify).notifier,
      );

      await notifier.search('test', _FakeSource(albums: [_album('a1')]));
      notifier.setMode(CatalogSearchMode.playlist);

      final state = container.read(catalogSearchProvider(ProviderType.spotify));
      expect(state.searchMode, CatalogSearchMode.playlist);
      expect(state.albums, isEmpty);
      expect(state.hasSearched, isFalse);
    });
  });

  group('CatalogSearch.reset', () {
    late ProviderContainer container;
    tearDown(() => container.dispose());

    test('clears results but preserves mode', () async {
      final s = setup();
      container = s.container;
      final notifier = container.read(
        catalogSearchProvider(ProviderType.spotify).notifier,
      )..setMode(CatalogSearchMode.playlist);

      await notifier.search('test', _FakeSource(albums: [_album('a1')]));
      notifier.reset();

      final state = container.read(catalogSearchProvider(ProviderType.spotify));
      expect(state.searchMode, CatalogSearchMode.playlist);
      expect(state.albums, isEmpty);
      expect(state.hasSearched, isFalse);
    });
  });

  group('generation counter (stale result suppression)', () {
    late ProviderContainer container;
    tearDown(() => container.dispose());

    test('reset during search discards results', () async {
      final s = setup();
      container = s.container;
      final notifier = container.read(
        catalogSearchProvider(ProviderType.spotify).notifier,
      );

      final source = _FakeSource(
        albums: [_album('a1')],
        delay: const Duration(milliseconds: 50),
      );

      final searchFuture = notifier.search('slow', source);
      notifier.reset();
      await searchFuture;

      final state = container.read(catalogSearchProvider(ProviderType.spotify));
      expect(
        state.albums,
        isEmpty,
        reason: 'stale search result discarded after reset',
      );
      expect(state.hasSearched, isFalse);
    });

    test('second search supersedes first', () async {
      final s = setup();
      container = s.container;
      final notifier = container.read(
        catalogSearchProvider(ProviderType.spotify).notifier,
      );

      final slowSource = _FakeSource(
        albums: [_album('slow')],
        delay: const Duration(milliseconds: 50),
      );
      final fastSource = _FakeSource(albums: [_album('fast')]);

      final first = notifier.search('slow', slowSource);
      final second = notifier.search('fast', fastSource);

      await Future.wait([first, second]);

      final state = container.read(catalogSearchProvider(ProviderType.spotify));
      expect(state.albums, hasLength(1));
      expect(
        state.albums.first.id,
        'fast',
        reason: 'second search wins over first',
      );
    });
  });

  group('provider family keying', () {
    late ProviderContainer container;
    tearDown(() => container.dispose());

    test('different providers get independent state', () async {
      final spotifySetup = setup();
      container =
          spotifySetup.container
            ..listen(catalogSearchProvider(ProviderType.appleMusic), (_, _) {});

      final spotifyNotifier = container.read(
        catalogSearchProvider(ProviderType.spotify).notifier,
      );
      final appleNotifier = container.read(
        catalogSearchProvider(ProviderType.appleMusic).notifier,
      );

      await spotifyNotifier.search(
        'test',
        _FakeSource(albums: [_album('s1'), _album('s2')]),
      );

      final spotifyState = container.read(
        catalogSearchProvider(ProviderType.spotify),
      );
      final appleState = container.read(
        catalogSearchProvider(ProviderType.appleMusic),
      );

      expect(spotifyState.albums, hasLength(2));
      expect(appleState.albums, isEmpty, reason: 'untouched provider');

      await appleNotifier.search('other', _FakeSource(albums: [_album('a1')]));

      final spotifyAfter = container.read(
        catalogSearchProvider(ProviderType.spotify),
      );
      expect(
        spotifyAfter.albums,
        hasLength(2),
        reason: 'Spotify state unchanged',
      );
    });
  });
}
