import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:lauschi/core/connectivity/connectivity_provider.dart';
import 'package:lauschi/core/database/app_database.dart' as db;
import 'package:lauschi/core/database/tile_repository.dart';
import 'package:lauschi/core/router/app_router.dart';
import 'package:lauschi/core/theme/app_theme.dart';
import 'package:lauschi/core/voice/title_voice.dart';
import 'package:lauschi/features/player/player_provider.dart';
import 'package:lauschi/features/player/player_state.dart';
import 'package:lauschi/features/player/widgets/now_playing_bar.dart';
import 'package:lauschi/features/tiles/screens/tile_detail/screen.dart';
import 'package:lauschi/features/tiles/widgets/audio_tile.dart';
import 'package:lauschi/features/tiles/widgets/title_label.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../../helpers/fake_player_notifier.dart';
import '../../../../helpers/player_error_harness.dart';

/// Talks until it is hushed.
class _FakeVoice extends Fake implements Voice {
  final _said = Completer<bool>();

  @override
  Future<bool> say(String text) => _said.future;

  @override
  Future<void> hush() async => _said.complete(false);

  @override
  Future<void> dispose() async {}
}

final _story = db.TileItem(
  id: 'a',
  title: 'Der Geist',
  cardType: 'episode',
  provider: 'ard_audiothek',
  providerUri: 'ard:item:a',
  isHeard: false,
  createdAt: DateTime(2026),
  totalTracks: 1,
  durationMs: 0,
  lastTrackNumber: 0,
  lastPositionMs: 0,
  lastElapsedMs: 0,
);

void main() {
  /// Whether the voice was loaded, which takes memory.
  late bool voiceLoaded;

  Future<void> open(
    WidgetTester tester,
    Map<String, Object> prefs, {
    List<db.TileItem>? episodes,
    PlaybackState player = const PlaybackState(isReady: true),
  }) async {
    SharedPreferences.setMockInitialValues(prefs);
    voiceLoaded = false;
    final router = GoRouter(
      routes: [
        GoRoute(
          path: '/',
          builder: (_, _) => const TileDetailScreen(tileId: 'pumuckl'),
        ),
        GoRoute(path: AppRoutes.player, builder: (_, _) => const Scaffold()),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          tileByIdProvider.overrideWith((_, _) => Stream.value(null)),
          childTilesProvider.overrideWith((_, _) => Stream.value(const [])),
          tileItemsProvider.overrideWith(
            (_, _) => Stream.value(episodes ?? [_story]),
          ),
          tileWeiterProvider.overrideWith((_, _) => null),
          playerProvider.overrideWith(() => FakePlayerNotifier(player)),
          isOnlineProvider.overrideWith(FakeOnline.new),
          titleVoiceProvider.overrideWith((_) {
            voiceLoaded = true;
            return _FakeVoice();
          }),
        ],
        child: MaterialApp.router(theme: buildAppTheme(), routerConfig: router),
      ),
    );
    await tester.pump();
    await tester.pump();
  }

  testWidgets('ARD episodes have no label and load no voice by default', (
    tester,
  ) async {
    await open(tester, {});

    expect(find.byType(AudioTile), findsOneWidget);
    expect(find.byType(TitleLabel), findsNothing);
    expect(voiceLoaded, isFalse);
  });

  testWidgets('ARD episodes have a label when a parent turned them on', (
    tester,
  ) async {
    await open(tester, {'kid.ard_title_labels': true});

    expect(find.byType(TitleLabel), findsOneWidget);
    expect(voiceLoaded, isTrue);
  });

  testWidgets('a tile that mixes providers has no labels', (tester) async {
    await open(
      tester,
      {'kid.ard_title_labels': true},
      episodes: [_story, _story.copyWith(id: 'b', provider: 'spotify')],
    );

    expect(find.byType(AudioTile), findsNWidgets(2));
    expect(find.byType(TitleLabel), findsNothing);
    expect(voiceLoaded, isFalse);
  });

  testWidgets('a title goes quiet when the bar opens the player', (
    tester,
  ) async {
    await open(
      tester,
      {'kid.ard_title_labels': true},
      player: const PlaybackState(
        isReady: true,
        track: TrackInfo(uri: 'ard:item:b', name: 'Die Insel'),
      ),
    );
    await tester.tap(find.byType(TitleLabel));
    await tester.pump();
    bool isReading() =>
        tester
            .widget<TitleLabel>(find.byType(TitleLabel, skipOffstage: false))
            .isReading;
    expect(isReading(), isTrue);

    await tester.tap(find.byType(NowPlayingBar));
    await tester.pump();

    expect(isReading(), isFalse);
  });
}
