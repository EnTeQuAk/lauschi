import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lauschi/core/ard/ard_api.dart';
import 'package:lauschi/core/ard/ard_models.dart';
import 'package:lauschi/core/ard/featured_shows.dart';
import 'package:lauschi/core/database/app_database.dart';
import 'package:lauschi/core/database/tile_item_repository.dart';
import 'package:lauschi/core/database/tile_repository.dart';
import 'package:lauschi/core/theme/app_theme.dart';
import 'package:lauschi/core/ui/undo_snackbar.dart';
import 'package:lauschi/features/parent/screens/discover_screen.dart';

const _pumuckl = ArdProgramSet(
  id: '1',
  title: 'Pumuckl - Der Hörspiel-Klassiker',
  numberOfElements: 19,
);
const _ohrenbaer = ArdProgramSet(
  id: '2',
  title: 'Ohrenbär',
  numberOfElements: 624,
  showType: ArdProgramSet.infiniteSeries,
);

final _dragon = ArdItem(
  id: '20',
  title: 'Der Drache im Einkaufswagen',
  duration: 420,
  publishDate: DateTime(2026),
  programSetId: '2',
  audios: const [
    ArdAudio(url: 'https://example.com/20.mp3', mimeType: 'audio/mp3'),
  ],
);

class _FakeArdApi extends ArdApi {
  _FakeArdApi({this.isOffline = false});

  bool isOffline;
  final List<String> queries = [];

  @override
  Future<List<ArdProgramSet>> getKidsShows() async {
    if (isOffline) {
      throw const ArdApiException('offline', isNetworkError: true);
    }
    return [_ohrenbaer, _pumuckl];
  }

  @override
  Future<List<ArdItem>> searchEpisodes(
    String query, {
    required List<String> showIds,
  }) async {
    queries.add(query);
    if (isOffline) {
      throw const ArdApiException('offline', isNetworkError: true);
    }
    return query == 'drache' ? [_dragon] : [];
  }
}

void main() {
  late _FakeArdApi api;
  late AppDatabase db;
  late ProviderContainer container;

  /// Shows the screen, opened from a tile named [tileToFill] if there's one.
  Future<void> pumpScreen(
    WidgetTester tester, {
    String? tileToFill,
    bool isOffline = false,
    bool featuredFails = false,
    List<FeaturedItem> featured = const [],
  }) async {
    api = _FakeArdApi(isOffline: isOffline);
    db = AppDatabase.forTesting(NativeDatabase.memory());
    container = ProviderContainer(
      overrides: [
        ardApiProvider.overrideWithValue(api),
        appDatabaseProvider.overrideWithValue(db),
        featuredItemsProvider.overrideWith(
          (ref) =>
              featuredFails
                  ? Future.error(const ArdApiException('offline'))
                  : Future.value(featured),
        ),
      ],
    );
    final tileId =
        tileToFill == null
            ? null
            : await container
                .read(tileRepositoryProvider)
                .insert(title: tileToFill);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          scaffoldMessengerKey: rootScaffoldMessengerKey,
          theme: buildAppTheme(),
          // As a tab of "Inhalte entdecken" shows it.
          home: Scaffold(
            body: DiscoverScreen(embedded: true, autoAssignTileId: tileId),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
  }

  /// Drift and Riverpod clean up with timers, which have to run before the
  /// test ends.
  Future<void> tearDownScreen(WidgetTester tester) async {
    rootScaffoldMessengerKey.currentState?.clearSnackBars();
    await tester.pumpWidget(const SizedBox());
    container.dispose();
    await tester.pump(const Duration(seconds: 10));
    await db.close();
  }

  Future<void> search(WidgetTester tester, String query) async {
    await tester.enterText(find.byType(TextField), query);
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
    await tester.pump();
  }

  testWidgets('a show is found with a typo', (tester) async {
    await pumpScreen(tester);
    await search(tester, 'pumukl');

    expect(find.text(_pumuckl.title), findsOneWidget);
    expect(find.text(_ohrenbaer.title), findsNothing);
    await tearDownScreen(tester);
  });

  testWidgets('an episode shows which show it is from', (tester) async {
    await pumpScreen(tester);
    await search(tester, 'drache');

    expect(find.text(_dragon.title), findsOneWidget);
    expect(find.textContaining('Ohrenbär'), findsOneWidget);
    await tearDownScreen(tester);
  });

  testWidgets('ARD is asked once you stop typing', (tester) async {
    await pumpScreen(tester);
    await tester.enterText(find.byType(TextField), 'dra');
    await tester.pump(const Duration(milliseconds: 100));
    await search(tester, ' drache ');

    expect(api.queries, ['drache']);
    await tearDownScreen(tester);
  });

  testWidgets('adding an episode files it under its show', (tester) async {
    await pumpScreen(tester);
    await search(tester, 'drache');
    await tester.tap(find.text(_dragon.title));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.byIcon(Icons.check_circle), findsOneWidget);
    expect(find.textContaining('hinzugefügt'), findsOneWidget);
    final tile = (await container.read(tileRepositoryProvider).getAll()).single;
    final item =
        (await container.read(tileItemRepositoryProvider).getAll()).single;
    expect(tile.title, 'Ohrenbär');
    expect(item.groupId, tile.id);
    expect(item.providerUri, _dragon.providerUri);
    await tearDownScreen(tester);
  });

  testWidgets('with a tile to fill, the episode goes there', (tester) async {
    await pumpScreen(tester, tileToFill: 'Gute Nacht');
    await search(tester, 'drache');
    await tester.tap(find.text(_dragon.title));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    final tile = (await container.read(tileRepositoryProvider).getAll()).single;
    final item =
        (await container.read(tileItemRepositoryProvider).getAll()).single;
    expect(tile.title, 'Gute Nacht');
    expect(item.groupId, tile.id);
    await tearDownScreen(tester);
  });

  testWidgets('an episode from another tile moves to the tile to fill', (
    tester,
  ) async {
    await pumpScreen(tester, tileToFill: 'Gute Nacht');
    final tiles = container.read(tileRepositoryProvider);
    final items = container.read(tileItemRepositoryProvider);
    final goodNight = (await tiles.getAll()).single;
    final other = await tiles.insert(title: 'Ohrenbär');
    await items.insertArdEpisode(
      title: _dragon.title,
      providerUri: _dragon.providerUri,
      audioUrl: _dragon.bestAudioUrl!,
      tileId: other,
    );
    await search(tester, 'drache');
    expect(find.byIcon(Icons.check_circle), findsNothing);

    await tester.tap(find.text(_dragon.title));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect((await items.getAll()).single.groupId, goodNight.id);
    expect(find.byIcon(Icons.check_circle), findsOneWidget);
    await tearDownScreen(tester);
  });

  testWidgets('says so when nothing matches', (tester) async {
    await pumpScreen(tester);
    await search(tester, 'xyz');

    expect(find.text('Nichts gefunden für »xyz«.'), findsOneWidget);
    await tearDownScreen(tester);
  });

  testWidgets('offline, matching shows stay and you can try again', (
    tester,
  ) async {
    await pumpScreen(tester);
    api.isOffline = true;
    await search(tester, 'ohrenbär');

    expect(find.text('Ohrenbär'), findsOneWidget);
    expect(find.text('Folgen konnten nicht geladen werden'), findsOneWidget);
    expect(find.textContaining('Nichts gefunden'), findsNothing);

    api.isOffline = false;
    await tester.tap(find.text('Erneut versuchen'));
    await tester.pump();
    await tester.pump();
    expect(find.text('Folgen konnten nicht geladen werden'), findsNothing);
    await tearDownScreen(tester);
  });

  testWidgets('opened offline, it says so at once and recovers by itself', (
    tester,
  ) async {
    await pumpScreen(tester, isOffline: true);
    expect(find.text('ARD Sounds nicht erreichbar'), findsOneWidget);

    api.isOffline = false;
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(find.text('ARD Sounds nicht erreichbar'), findsNothing);
    expect(find.text(_ohrenbaer.title), findsOneWidget);
    await tearDownScreen(tester);
  });

  testWidgets('a search leaves the scroll position of both lists alone', (
    tester,
  ) async {
    await pumpScreen(
      tester,
      featured: [
        for (var i = 0; i < 9; i++)
          FeaturedItem(
            title: 'Geschichte $i',
            showTitle: 'Ohrenbär',
            showId: '2',
            parts: [_dragon],
          ),
      ],
    );
    double offset(Axis axis) =>
        tester
            .stateList<ScrollableState>(find.byType(Scrollable))
            .firstWhere(
              (s) =>
                  axisDirectionToAxis(s.axisDirection) == axis &&
                  s.position.maxScrollExtent > 0,
            )
            .position
            .pixels;

    await tester.drag(find.text('Geschichte 1'), const Offset(-300, 0));
    await tester.pump(const Duration(seconds: 1));
    final sideways = offset(Axis.horizontal);
    expect(sideways, greaterThan(0));

    await search(tester, 'pumuckl');
    await tester.tap(find.byIcon(Icons.close_rounded));
    await tester.pump();
    await tester.pump();

    expect(offset(Axis.horizontal), sideways);
    expect(offset(Axis.vertical), 0);
    await tearDownScreen(tester);
  });

  testWidgets('without featured stories you still see all shows', (
    tester,
  ) async {
    await pumpScreen(tester, featuredFails: true);

    expect(find.text(_ohrenbaer.title), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await tearDownScreen(tester);
  });

  testWidgets('after a cleared search the keyboard stays away', (tester) async {
    await pumpScreen(tester);
    await search(tester, 'pumuckl');
    await tester.tap(find.byIcon(Icons.close_rounded));
    await tester.pump();

    final navigator = tester.state<NavigatorState>(find.byType(Navigator))
      ..push(MaterialPageRoute<void>(builder: (_) => const Scaffold()));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    navigator.pop();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));

    expect(tester.testTextInput.isVisible, isFalse);
    await tearDownScreen(tester);
  });

  testWidgets('clearing the search shows all shows again', (tester) async {
    await pumpScreen(tester);
    await search(tester, 'pumuckl');
    expect(find.text(_ohrenbaer.title), findsNothing);

    await tester.tap(find.byIcon(Icons.close_rounded));
    await tester.pump();

    expect(find.text('ALLE SENDUNGEN'), findsOneWidget);
    expect(find.text(_ohrenbaer.title), findsOneWidget);
    expect(find.byIcon(Icons.close_rounded), findsNothing);
    await tearDownScreen(tester);
  });
}
