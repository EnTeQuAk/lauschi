import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:lauschi/core/catalog/catalog_service.dart';
import 'package:lauschi/core/catalog/series_search.dart';
import 'package:lauschi/features/parent/screens/browse_catalog/catalog_search_notifier.dart';

CatalogSeries _series(String title, {List<String> aliases = const []}) =>
    CatalogSeries(
      id: title,
      title: title,
      aliases: aliases,
      spotifyArtistIds: const [],
    );

List<String> _find(String query, List<CatalogSeries> series) => [
  for (final s in SeriesSearch(series).search(query)) s.title,
];

/// [title] in lower case, with everything but letters and digits as spaces.
String _withoutPunctuation(String title) =>
    title
        .toLowerCase()
        .replaceAll(RegExp("['’]"), '')
        .replaceAll(RegExp('[^a-zäöüßéèêáàçñ0-9]+'), ' ')
        .trim();

const _twoLetters = {'ä': 'ae', 'ö': 'oe', 'ü': 'ue', 'ß': 'ss'};
const _oneLetter = {'ä': 'a', 'ö': 'o', 'ü': 'u', 'ß': 'ss'};

String _withUmlautsAs(Map<String, String> letters, String title) => title
    .toLowerCase()
    .replaceAllMapped(RegExp('[äöüß]'), (m) => letters[m[0]]!);

/// [title] with one letter of its longest word dropped, replaced or swapped
/// with the next one. Null when no word has five letters.
String? _withTypo(String title, Random random) {
  final words = title.split(' ');
  final longest = words.reduce((a, b) => b.length > a.length ? b : a);
  if (longest.length < 5) return null;
  final i = 1 + random.nextInt(longest.length - 2);
  final typo = switch (random.nextInt(3)) {
    0 => longest.replaceRange(i, i + 1, ''),
    1 => longest.replaceRange(i, i + 1, 'x'),
    _ => longest.replaceRange(i, i + 2, longest[i + 1] + longest[i]),
  };
  return title.replaceFirst(longest, typo);
}

void main() {
  group('SeriesSearch', () {
    for (final (query, title) in [
      ('BENJAMIN BLÜMCHEN', 'Benjamin Blümchen'),
      ('Benjamin Bluemchen', 'Benjamin Blümchen'),
      ('Benjamin Blumchen', 'Benjamin Blümchen'),
      ('Bibi Tina', 'Bibi & Tina'),
      ('bibi und tina', 'Bibi & Tina'),
      ('pawpatrol', 'PAW Patrol'),
      ('paw-patrol', 'PAW Patrol'),
      ('Käpt’n Sharky', "Käpt'n Sharky"),
      ('Käptn Sharky', "Käpt'n Sharky"),
      ('Kaeptn Sharky', "Käpt'n Sharky"),
      ('???', 'Die drei ??? Kids'),
      ('drei fragezeichen', 'Die drei ??? Kids'),
      ('!!!', 'Die drei !!!'),
      ('drei ausrufezeichen', 'Die drei !!!'),
      ('cafe', 'Café Krümel'),
      ('café', 'Cafe Krümel'),
      ('weiss', 'Schneeweißchen'),
      ('tina bibi', 'Bibi & Tina'),
      ('  yakari ', 'Yakari'),
    ]) {
      test('"$query" finds "$title"', () {
        expect(_find(query, [_series(title)]), [title]);
      });
    }

    for (final (query, title) in [
      ('blocksbreg', 'Bibi Blocksberg'),
      ('ninjgo', 'Ninjago'),
      ('pipi langstrumpf', 'Pippi Langstrumpf'),
      ('blumxhen', 'Benjamin Blümchen'),
      ('blümhcen', 'Benjamin Blümchen'),
      ('conny', 'Conni'),
      ('langstrunmf', 'Pippi Langstrumpf'),
      ('pipi langs', 'Pippi Langstrumpf'),
    ]) {
      test('"$query" finds "$title" despite the typo', () {
        expect(_find(query, [_series(title)]), [title]);
      });
    }

    for (final (query, title) in [
      ('sum', 'Sam'),
      ('mxrxo', 'Marko'),
      ('bibi yakari', 'Bibi Blocksberg'),
      ('', 'Yakari'),
      (' - ', 'Yakari'),
    ]) {
      test('"$query" does not find "$title"', () {
        expect(_find(query, [_series(title)]), isEmpty);
      });
    }

    test('the words of a query have to be in the same title', () {
      final series = _series(
        'Bibi Blocksberg',
        aliases: ['Hexe Kartoffelbrei'],
      );

      expect(_find('hexe blocksberg', [series]), isEmpty);
    });

    test('an exact title comes first, then the start, then anywhere', () {
      expect(
        _find('conni', [
          _series('Neues von Conni'),
          _series('Conni & Co'),
          _series('Conni'),
        ]),
        ['Conni', 'Conni & Co', 'Neues von Conni'],
      );
    });

    test('whole words come before parts of words', () {
      expect(
        _find('conni co', [
          _series('Meine Freundin Conni'),
          _series('Conni & Co'),
        ]),
        ['Conni & Co', 'Meine Freundin Conni'],
      );
    });

    test('whole words come first with a typo too', () {
      expect(
        _find('coni co', [
          _series('Meine Freundin Conni'),
          _series('Conni & Co'),
        ]),
        ['Conni & Co', 'Meine Freundin Conni'],
      );
    });

    test('a title comes before an alias that matches the same way', () {
      expect(
        _find('frozen', [
          _series('Die Eiskönigin', aliases: ['Frozen']),
          _series('Frozen'),
        ]),
        ['Frozen', 'Die Eiskönigin'],
      );
    });

    test('equal matches keep the order of the catalog', () {
      expect(_find('hexe', [_series('Hexe Lilli'), _series('Hexe Anna')]), [
        'Hexe Lilli',
        'Hexe Anna',
      ]);
    });

    test('a similar title is left out when the query matches as typed', () {
      expect(_find('conni', [_series('Conny'), _series('Conni')]), ['Conni']);
    });
  });

  group('SeriesSearch on the shipped catalog', () {
    late List<CatalogSeries> all;
    late SeriesSearch search;

    setUpAll(() async {
      TestWidgetsFlutterBinding.ensureInitialized();
      all = (await CatalogService.load()).all;
      search = SeriesSearch(all);
    });

    /// The queries [typed] makes of the titles that don't bring their series
    /// into the cards the browse screen shows.
    List<String> missed(String? Function(String title) typed) => [
      for (final s in all)
        if (typed(s.title) case final query?)
          if (!search.search(query).take(maxCatalogResults).contains(s))
            '$query (${s.title})',
    ];

    test('every title finds its series', () {
      expect(missed((title) => title), isEmpty);
    });

    test('every title finds its series without punctuation', () {
      expect(missed(_withoutPunctuation), isEmpty);
    });

    test('every title finds its series without spaces', () {
      expect(missed((t) => t.replaceAll(' ', '')), isEmpty);
    });

    test('every title finds its series with ue or u for ü', () {
      expect(missed((t) => _withUmlautsAs(_twoLetters, t)), isEmpty);
      expect(missed((t) => _withUmlautsAs(_oneLetter, t)), isEmpty);
    });

    test('every title finds its series with one typo', () {
      // Every title gets the same typo in every run, also when the catalog
      // grows. Umlauts and ß are typed as two letters, because a typo in one of
      // them counts twice.
      expect(
        missed(
          (t) => _withTypo(
            _withoutPunctuation(_withUmlautsAs(_twoLetters, t)),
            Random(42),
          ),
        ),
        isEmpty,
      );
    });

    for (final (query, id) in [
      ('Benjamin Blumchen', 'benjamin_bluemchen'),
      ('Fuenf Freunde', 'fuenf_freunde'),
      ('5 freunde', 'fuenf_freunde'),
      ('Bibi Tina', 'bibi_und_tina'),
      ('pawpatrol', 'paw_patrol'),
      ('wasistwas', 'was_ist_was'),
      ('pipi langstrumpf', 'pippi_langstrumpf'),
      ('Käpt’n Sharky', 'kaept_n_sharky'),
      ('drei fragezeichen', 'die_drei_fragezeichen_kids'),
      ('die drei !!!', 'die_drei_ausrufezeichen'),
      ('bibi blocksbreg', 'bibi_blocksberg'),
      ('hexe lili', 'hexe_lilli'),
      ('pumuckel', 'pumuckl'),
    ]) {
      test('"$query" shows $id first', () {
        expect(search.search(query).first.id, id);
      });
    }

    for (final query in [
      'Taylor Swift',
      'Helene Fischer',
      'Star Wars',
      'Beatles',
      'Coldplay',
      'xyznonexistent123',
    ]) {
      test('"$query" finds nothing', () {
        expect(search.search(query), isEmpty);
      });
    }
  });
}
