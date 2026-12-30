import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart' show CustomSemanticsAction;
import 'package:flutter_test/flutter_test.dart';
import 'package:lauschi/core/database/app_database.dart' as db;
import 'package:lauschi/core/router/app_router.dart';
import 'package:lauschi/core/theme/app_theme.dart';
import 'package:lauschi/features/player/player_provider.dart';
import 'package:lauschi/features/tiles/screens/tile_detail/widgets/episode_grid.dart';
import 'package:lauschi/features/tiles/widgets/audio_tile.dart';
import 'package:lauschi/features/tiles/widgets/title_label.dart';

db.TileItem _episode(int n, {bool unavailable = false}) => db.TileItem(
  id: 'ep$n',
  title: 'Folge $n',
  cardType: 'album',
  provider: 'spotify',
  providerUri: 'spotify:album:ep$n',
  isHeard: false,
  createdAt: DateTime(2026),
  totalTracks: 1,
  durationMs: 0,
  lastTrackNumber: 0,
  lastPositionMs: 0,
  lastElapsedMs: 0,
  episodeNumber: n,
  markedUnavailable: unavailable ? DateTime(2026) : null,
);

db.TileItem _ardEpisode(String id, {String? title, int? part}) =>
    _episode(1).copyWith(
      id: id,
      title: title ?? 'Geschichte $id',
      provider: 'ard_audiothek',
      providerUri: 'ard:item:$id',
      episodeNumber: const Value(null),
      partNumber: Value(part),
    );

final _episodes = [for (var n = 1; n <= 40; n++) _episode(n)];

const PlayerGridState _idle = (
  isPlaying: false,
  isReady: true,
  isLoading: false,
  isFinished: false,
  track: null,
  activeCardId: null,
);

const _gridSize = Size(400, 400);

/// The grid on a page of its own, so a test can push a screen on top
/// and pop it again like the player does. The Weiter id and episodes
/// live in notifiers inside the page, like the providers the real tile
/// detail watches, so they update the grid while it is covered.
class _Harness extends StatelessWidget {
  const _Harness({
    required this.navigatorKey,
    required this.weiter,
    required this.episodes,
    required this.stored,
    this.onUnavailableTap,
    this.labels = false,
    this.latestFirst = false,
    this.onCardTap,
    this.onReadTitle,
    this.readingId,
    this.size = _gridSize,
  });

  final GlobalKey<NavigatorState> navigatorKey;
  final ValueNotifier<String?> weiter;
  final ValueNotifier<List<db.TileItem>> episodes;

  /// The Weiter id in the database, which can be ahead of [weiter] while
  /// the grid is covered (Riverpod pauses covered screens).
  final ValueNotifier<String?> stored;
  final VoidCallback? onUnavailableTap;
  final bool labels;
  final bool latestFirst;
  final void Function(db.TileItem)? onCardTap;
  final void Function(String, String)? onReadTitle;
  final String? readingId;
  final Size size;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      navigatorKey: navigatorKey,
      navigatorObservers: [routeObserver],
      theme: buildAppTheme(),
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox.fromSize(
            size: size,
            child: ListenableBuilder(
              listenable: Listenable.merge([weiter, episodes]),
              builder:
                  (context, _) => EpisodeGrid(
                    episodes: episodes.value,
                    weiterId: weiter.value,
                    player: _idle,
                    showTitleLabels: labels,
                    latestFirst: latestFirst,
                    onCardTap: onCardTap ?? (_) {},
                    onReadTitle: onReadTitle,
                    readingId: readingId,
                    onUnavailableTap: onUnavailableTap ?? () {},
                    readWeiter: () async => stored.value,
                  ),
            ),
          ),
        ),
      ),
    );
  }
}

void main() {
  late GlobalKey<NavigatorState> navigatorKey;
  late ValueNotifier<String?> weiter;
  late ValueNotifier<List<db.TileItem>> episodes;
  late ValueNotifier<String?> stored;

  setUp(() {
    navigatorKey = GlobalKey<NavigatorState>();
    weiter = ValueNotifier('ep25');
    episodes = ValueNotifier(_episodes);
    stored = ValueNotifier('ep25');
  });

  Future<void> pumpGrid(
    WidgetTester tester, {
    VoidCallback? onTap,
    bool labels = false,
    bool latestFirst = false,
    void Function(db.TileItem)? onCardTap,
    void Function(String, String)? onReadTitle,
    String? readingId,
    Size size = _gridSize,
  }) async {
    await tester.pumpWidget(
      _Harness(
        navigatorKey: navigatorKey,
        weiter: weiter,
        episodes: episodes,
        stored: stored,
        onUnavailableTap: onTap,
        labels: labels,
        latestFirst: latestFirst,
        onCardTap: onCardTap,
        onReadTitle: onReadTitle,
        readingId: readingId,
        size: size,
      ),
    );
    await tester.pump();
  }

  double offset(WidgetTester tester) =>
      tester.widget<GridView>(find.byType(GridView)).controller!.offset;

  double expectedOffset(String id) {
    final index = _episodes.indexWhere((e) => e.id == id);
    return weiterScrollOffset(
      index: index,
      columns: 2,
      width: _gridSize.width,
      viewportHeight: _gridSize.height,
      labelHeight: 0,
    );
  }

  Future<void> coverWithPlayer(WidgetTester tester) async {
    navigatorKey.currentState!.push(
      MaterialPageRoute<void>(builder: (_) => const Scaffold()),
    );
    await tester.pumpAndSettle();
  }

  Future<void> comeBack(WidgetTester tester) async {
    navigatorKey.currentState!.pop();
    await tester.pumpAndSettle();
  }

  testWidgets('opens at the Weiter card', (tester) async {
    await pumpGrid(tester);

    expect(offset(tester), expectedOffset('ep25'));
    expect(find.text('Weiter'), findsOneWidget);
  });

  testWidgets('a Weiter change while visible does not move the grid', (
    tester,
  ) async {
    await pumpGrid(tester);
    final before = offset(tester);

    weiter.value = 'ep3';
    await tester.pumpAndSettle();

    expect(offset(tester), before);
  });

  testWidgets('coming back after the Weiter card moved scrolls to it', (
    tester,
  ) async {
    await pumpGrid(tester);
    await coverWithPlayer(tester);

    weiter.value = 'ep35';
    stored.value = 'ep35';
    await comeBack(tester);

    expect(offset(tester), expectedOffset('ep35'));
  });

  testWidgets('coming back follows the stored Weiter, not the covered '
      "widget's stale one (10-08: scrolled to 233 with Weiter on 234)", (
    tester,
  ) async {
    await pumpGrid(tester);
    await coverWithPlayer(tester);

    // The finish moved Weiter in the database, the covered screen didn't
    // hear about it yet.
    stored.value = 'ep35';
    await comeBack(tester);

    expect(offset(tester), expectedOffset('ep35'));
  });

  testWidgets('coming back to the first card scrolls up to the top', (
    tester,
  ) async {
    await pumpGrid(tester);
    await coverWithPlayer(tester);

    weiter.value = 'ep1';
    stored.value = 'ep1';
    await comeBack(tester);

    expect(offset(tester), 0);
  });

  testWidgets('coming back with Weiter unchanged keeps the kid view', (
    tester,
  ) async {
    await pumpGrid(tester);
    tester.widget<GridView>(find.byType(GridView)).controller!.jumpTo(100);
    await tester.pump();

    await coverWithPlayer(tester);
    await comeBack(tester);

    expect(offset(tester), 100);
  });

  testWidgets('a tile without a Weiter card opens at the top', (tester) async {
    weiter.value = null;
    await pumpGrid(tester);

    expect(offset(tester), 0);
    expect(find.text('Weiter'), findsNothing);
  });

  testWidgets('an unavailable card explains itself on tap', (tester) async {
    var explained = 0;
    episodes.value = [_episode(1, unavailable: true), _episode(2)];
    weiter.value = 'ep2';
    await pumpGrid(tester, onTap: () => explained++);

    await tester.tap(find.bySemanticsLabel(RegExp('nicht mehr verfügbar')));

    expect(explained, 1);
  });

  group('ARD Sounds episodes', () {
    TitleLabel label(WidgetTester tester, String title) => tester.widget(
      find.byWidgetPredicate((w) => w is TitleLabel && w.title == title),
    );

    testWidgets('carry their full title on a label', (tester) async {
      episodes.value = [_ardEpisode('a', title: 'Der Geist'), _ardEpisode('b')];
      await pumpGrid(tester, labels: true);

      expect(find.text('Der Geist'), findsOneWidget);
      expect(find.byType(TitleLabel), findsNWidgets(2));
    });

    testWidgets('name their part only when titles repeat', (tester) async {
      episodes.value = [
        _ardEpisode('a', title: 'Der Schatz', part: 1),
        _ardEpisode('b', title: 'Der Schatz', part: 2),
        _ardEpisode('c', title: 'Die Insel', part: 3),
      ];
      await pumpGrid(tester, labels: true, size: const Size(400, 800));

      expect(find.text('Der Schatz, Teil 1'), findsOneWidget);
      expect(find.text('Der Schatz, Teil 2'), findsOneWidget);
      expect(find.text('Die Insel'), findsOneWidget);
      expect(find.bySemanticsLabel('Der Schatz, Teil 2'), findsOneWidget);
    });

    testWidgets('keep their colour when a new episode comes first', (
      tester,
    ) async {
      final known = [for (final id in 'abc'.split('')) _ardEpisode(id)];
      episodes.value = known;
      await pumpGrid(
        tester,
        labels: true,
        latestFirst: true,
        size: const Size(400, 800),
      );
      final before = label(tester, 'Geschichte a').color;

      episodes.value = [_ardEpisode('neu'), ...known];
      await tester.pump();

      expect(label(tester, 'Geschichte a').color, before);
      expect(label(tester, 'Geschichte neu').color, isNot(before));
    });

    testWidgets('keep their colour when a new episode comes last', (
      tester,
    ) async {
      final known = [for (final id in 'abc'.split('')) _ardEpisode(id)];
      episodes.value = known;
      await pumpGrid(tester, labels: true, size: const Size(400, 800));
      final before = label(tester, 'Geschichte a').color;

      episodes.value = [...known, _ardEpisode('neu')];
      await tester.pump();

      expect(label(tester, 'Geschichte a').color, before);
    });

    testWidgets('open at the Weiter card, label height included', (
      tester,
    ) async {
      episodes.value = [for (var n = 0; n < 40; n++) _ardEpisode('$n')];
      weiter.value = '25';
      await pumpGrid(tester, labels: true);

      final card = tester.getTopLeft(find.byKey(const ValueKey('25')));
      expect(card.dy, moreOrLessEquals(_gridSize.height * 0.3));
    });

    testWidgets('stand in four columns on an upright iPad', (tester) async {
      tester.view.physicalSize = const Size(820, 1180);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      weiter.value = null;
      episodes.value = [for (var n = 0; n < 8; n++) _ardEpisode('$n')];
      await pumpGrid(tester, labels: true, size: const Size(820, 1180));

      double top(String id) => tester.getTopLeft(find.byKey(ValueKey(id))).dy;
      expect(top('3'), top('0'));
      expect(top('4'), greaterThan(top('0')));
    });

    testWidgets('keep a square picture above the label', (tester) async {
      episodes.value = [_ardEpisode('a')];
      weiter.value = null;
      await pumpGrid(tester, labels: true);

      final tile = tester.getRect(find.byType(AudioTile));
      final picture = tester.getRect(find.byType(TitleLabel)).top - tile.top;
      expect(picture, moreOrLessEquals(tile.width));
    });

    testWidgets('read the label and play the picture', (tester) async {
      final read = <String>[];
      final played = <String>[];
      weiter.value = null;
      episodes.value = [_ardEpisode('a', title: 'Der Geist')];
      await pumpGrid(
        tester,
        labels: true,
        onReadTitle: (_, title) => read.add(title),
        onCardTap: (card) => played.add(card.id),
      );

      await tester.tap(find.byIcon(Icons.chat_rounded));
      await tester.tap(find.text('Der Geist'));
      expect(read, ['Der Geist', 'Der Geist']);
      expect(played, isEmpty);

      final tile = tester.getRect(find.byType(AudioTile));
      await tester.tapAt(tile.topCenter + const Offset(0, 60));
      expect(played, ['a']);
      expect(read, hasLength(2));
    });

    testWidgets('light up one bubble when two titles are the same', (
      tester,
    ) async {
      episodes.value = [
        _ardEpisode('a', title: 'Das Buchstabenmonster'),
        _ardEpisode('b', title: 'Das Buchstabenmonster'),
      ];
      await pumpGrid(
        tester,
        labels: true,
        onReadTitle: (_, _) {},
        readingId: 'b',
      );

      final labels = tester.widgetList<TitleLabel>(find.byType(TitleLabel));
      expect([for (final l in labels) l.isReading], [false, true]);
    });

    testWidgets('are read by a screen reader action too', (tester) async {
      final semantics = tester.ensureSemantics();
      final read = <String>[];
      weiter.value = null;
      episodes.value = [_ardEpisode('a', title: 'Der Geist')];
      await pumpGrid(
        tester,
        labels: true,
        onReadTitle: (_, title) => read.add(title),
      );

      const action = CustomSemanticsAction(label: 'Titel vorlesen');
      final card = find.semantics.byLabel('Der Geist');
      expect(card, findsOne);
      tester.semantics.customAction(card, action);

      expect(read, ['Der Geist']);
      semantics.dispose();
    });

    testWidgets('play on the label too when there is no voice', (tester) async {
      final played = <String>[];
      weiter.value = null;
      episodes.value = [_ardEpisode('a', title: 'Der Geist')];
      await pumpGrid(
        tester,
        labels: true,
        onCardTap: (card) => played.add(card.id),
      );

      expect(find.byIcon(Icons.chat_rounded), findsNothing);
      await tester.tap(find.text('Der Geist'));
      expect(played, ['a']);
    });
  });
}
