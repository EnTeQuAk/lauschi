import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lauschi/core/connectivity/connectivity_provider.dart';
import 'package:lauschi/core/database/app_database.dart' as db;
import 'package:lauschi/core/database/tile_repository.dart';
import 'package:lauschi/core/theme/app_theme.dart';
import 'package:lauschi/core/voice/title_voice.dart';
import 'package:lauschi/features/player/player_provider.dart';
import 'package:lauschi/features/player/player_state.dart';
import 'package:lauschi/features/tiles/screens/tile_detail/screen.dart';
import 'package:lauschi/features/tiles/widgets/audio_tile.dart';
import 'package:lauschi/features/tiles/widgets/title_label.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _SilentVoice extends Fake implements Voice {
  @override
  Future<void> dispose() async {}
}

class _IdlePlayer extends PlayerNotifier {
  @override
  PlaybackState build() => const PlaybackState(isReady: true);
}

class _Online extends IsOnline {
  @override
  bool build() => true;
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

  Future<void> open(WidgetTester tester, Map<String, Object> prefs) async {
    SharedPreferences.setMockInitialValues(prefs);
    voiceLoaded = false;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          tileByIdProvider.overrideWith((_, _) => Stream.value(null)),
          childTilesProvider.overrideWith((_, _) => Stream.value(const [])),
          tileItemsProvider.overrideWith((_, _) => Stream.value([_story])),
          tileWeiterProvider.overrideWith((_, _) => null),
          playerProvider.overrideWith(_IdlePlayer.new),
          isOnlineProvider.overrideWith(_Online.new),
          titleVoiceProvider.overrideWith((_) {
            voiceLoaded = true;
            return _SilentVoice();
          }),
        ],
        child: MaterialApp(
          theme: buildAppTheme(),
          home: const TileDetailScreen(tileId: 'pumuckl'),
        ),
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
}
