import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:lauschi/core/catalog/catalog_service.dart';
import 'package:lauschi/core/catalog/title_search.dart';
import 'package:lauschi/features/parent/screens/browse_catalog/catalog_search_notifier.dart';

CatalogSeries _series(String title, {List<String> aliases = const []}) =>
    CatalogSeries(
      id: title,
      title: title,
      aliases: aliases,
      spotifyArtistIds: const [],
    );

TitleSearch<CatalogSeries> _searchIn(List<CatalogSeries> series) =>
    TitleSearch(series, title: (s) => s.title, aliases: (s) => s.aliases);

List<String> _find(String query, List<CatalogSeries> series) => [
  for (final s in _searchIn(series).search(query)) s.title,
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
  group('TitleSearch', () {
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
      ('maus', 'Lotta aus der Krachmacherstraße'),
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

    test('titles come before aliases, and their start before the rest', () {
      expect(
        _find('stern', [
          _series('Peterchen', aliases: ['Der kleine Stern']),
          _series('Ponyhof', aliases: ['Sternenpferde']),
          _series('Lauras Stern'),
          _series('Sternenschweif'),
          _series('Himmelslicht', aliases: ['Stern']),
          _series('Stern'),
        ]),
        [
          'Stern',
          'Himmelslicht',
          'Sternenschweif',
          'Lauras Stern',
          'Ponyhof',
          'Peterchen',
        ],
      );
    });

    test('a typo counts when no series on the tab matches as typed', () {
      final search = _searchIn([
        _series('Liliane Susewind'),
        _series('Hexe Lilli'),
      ]);

      expect(search.search('lili').single.title, 'Liliane Susewind');
      expect(
        search
            .search('lili', where: (s) => s.title != 'Liliane Susewind')
            .single
            .title,
        'Hexe Lilli',
      );
    });

    test('the start of a title comes before the middle of a word', () {
      expect(_find('pa', [_series('Peppa Pig'), _series('PAW Patrol')]), [
        'PAW Patrol',
        'Peppa Pig',
      ]);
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

  group('TitleSearch on the shipped catalog', () {
    late List<CatalogSeries> all;
    late TitleSearch<CatalogSeries> search;

    setUpAll(() async {
      TestWidgetsFlutterBinding.ensureInitialized();
      all = (await CatalogService.load()).all;
      search = _searchIn(all);
    });

    /// The cards the browse screen shows for [query]. It has a tab for music
    /// and one for everything else.
    Iterable<CatalogSeries> cards(String query, {required bool isMusic}) =>
        search
            .search(query, where: (s) => s.isMusic == isMusic)
            .take(maxCatalogResults);

    /// The queries [typed] makes of the titles that don't bring their series
    /// into the cards.
    List<String> missed(String? Function(String title) typed) => [
      for (final s in all)
        if (typed(s.title) case final query?)
          if (!cards(query, isMusic: s.isMusic).contains(s))
            '$query (${s.title})',
    ];

    test('every title finds its series', () {
      expect(missed((title) => title), isEmpty);
    });

    test('every alias finds its series', () {
      expect([
        for (final s in all)
          for (final alias in s.aliases)
            if (!cards(alias, isMusic: s.isMusic).contains(s))
              '$alias (${s.title})',
      ], isEmpty);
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
      // Only a part of the title.
      ('???', 'die_drei_fragezeichen_kids'),
      ('!!!', 'die_drei_ausrufezeichen'),
      ('bibi', 'bibi_blocksberg'),
      ('blocksberg', 'bibi_blocksberg'),
      ('fünf', 'fuenf_freunde'),
      ('findus', 'pettersson_und_findus'),
      ('kleine hexe', 'die_kleine_hexe'),
      ('krachmacherstraße', 'die_kinder_aus_der_krachmacherstrasse'),
      ('lausemaus', 'leo_lausemaus'),
      ('lilli', 'hexe_lilli'),
      ('lillifee', 'prinzessin_lillifee'),
      ('monika häuschen', 'die_kleine_schnecke_monika_haeuschen'),
      ('rabe socke', 'der_kleine_rabe_socke'),
      ('sam', 'feuerwehrmann_sam'),
      ('sandmann', 'unser_sandmaennchen'),
      ('schule der magischen tiere', 'die_schule_der_magischen_tiere'),
      ('siebenschläfer', 'bobo_siebenschlaefer'),
      ('tkkg', 'tkkg_junior'),
      ('wieso', 'wieso_weshalb_warum'),
      ('zuckowski', 'rolf_zuckowski'),
      // The start of a title, also a word further back in another one.
      ('laura', 'lauras_stern'),
      ('simsa', 'simsalagrimm'),
      ('stern', 'sternenschweif'),
      // Umlauts and ß on a keyboard without them.
      ('Benjamin Blumchen', 'benjamin_bluemchen'),
      ('Fuenf Freunde', 'fuenf_freunde'),
      ('eiskoenigin', 'die_eiskoenigin'),
      ('bullerbu', 'bullerbue'),
      ('lowenzahn', 'loewenzahn'),
      ('otfried preussler', 'otfried_preussler'),
      ('rauber hotzenplotz', 'raeuber_hotzenplotz'),
      ('schlumpfe', 'die_schluempfe'),
      // Punctuation, spaces and small words.
      ('paw patrol', 'paw_patrol'),
      ('pawpatrol', 'paw_patrol'),
      ('Bibi Tina', 'bibi_und_tina'),
      ('bibi & tina', 'bibi_und_tina'),
      ('die drei !!!', 'die_drei_ausrufezeichen'),
      ('drei fragezeichen', 'die_drei_fragezeichen_kids'),
      ('hanni nanni', 'hanni_und_nanni'),
      ('huibuh', 'hui_buh_neue_welt'),
      ('jan und henry', 'jan_und_henry'),
      ('Käpt’n Sharky', 'kaept_n_sharky'),
      ('mein lotta leben', 'mein_lotta_leben'),
      ('sponge bob', 'spongebob_schwammkopf'),
      ('wasistwas', 'was_ist_was'),
      ('wieso weshalb warum', 'wieso_weshalb_warum'),
      // Other names.
      ('5 freunde', 'fuenf_freunde'),
      ('fünf geschwister', '5_geschwister'),
      ('3 ???', 'die_drei_fragezeichen_kids'),
      ('die 3 fragezeichen', 'die_drei_fragezeichen_kids'),
      ('die 3 !!!', 'die_drei_ausrufezeichen'),
      ('asterix und obelix', 'asterix'),
      ('elsa', 'die_eiskoenigin'),
      ('kapitän sharky', 'kaept_n_sharky'),
      ('kuh lieselotte', 'lieselotte_filmhoerspiele'),
      ('lasse und maja', 'detektivbuero_lassemaja'),
      ('lightning mcqueen', 'cars'),
      ('ohnezahn', 'drachenzaehmen_leicht_gemacht'),
      ('pepper pig', 'peppa_pig_hoerspiele'),
      ('tigerente', 'janosch'),
      ('törö', 'benjamin_bluemchen'),
      ('wicky', 'wickie'),
      ('frozen', 'die_eiskoenigin'),
      ('peppa wutz', 'peppa_pig_hoerspiele'),
      ('tintenherz', 'tintenwelt'),
      // Typos.
      ('katpn', 'kaept_n_sharky'),
      ('bibi blocksbreg', 'bibi_blocksberg'),
      ('bobo siebenschlefer', 'bobo_siebenschlaefer'),
      ('coni', 'conni'),
      ('connie', 'conni'),
      ('feuerwehrman sam', 'feuerwehrmann_sam'),
      ('gregs tagebcuh', 'gregs_tagebuch'),
      ('hexe lili', 'hexe_lilli'),
      ('hotzenplots', 'raeuber_hotzenplotz'),
      ('jakari', 'yakari'),
      ('mirakulous', 'miraculous'),
      ('ninjargo', 'lego_ninjago'),
      ('petterson und findus', 'pettersson_und_findus'),
      ('pipi langstrumpf', 'pippi_langstrumpf'),
      ('pumuckel', 'pumuckl'),
      ('teufelskiker', 'teufelskicker'),
      ('wicki', 'wickie'),
    ]) {
      test('"$query" shows $id first', () {
        expect(search.search(query).first.id, id);
      });
    }

    for (final (query, ids) in [
      ('bibi', ['bibi_blocksberg', 'bibi_und_tina']),
      ('conni', ['conni', 'meine_freundin_conni']),
      ('die drei', ['die_drei_fragezeichen_kids', 'die_drei_ausrufezeichen']),
      ('hexe', ['hexe_lilli', 'die_kleine_hexe']),
      ('lego', ['lego_ninjago', 'lego_city']),
      ('lotta', ['mein_lotta_leben', 'lotta_aus_der_krachmacherstrasse']),
      ('mira', ['miraculous', 'mira_und_das_fliegende_haus']),
      ('räuber', ['raeuber_hotzenplotz', 'ronja_raeubertochter']),
      ('stern', ['sternenschweif', 'sternenfohlen']),
    ]) {
      test('"$query" shows ${ids.join(' and ')}', () {
        final shown = cards(query, isMusic: false).map((s) => s.id);
        expect(shown, containsAll(ids));
      });
    }

    for (final (title, id) in [
      ('benjamin blümchen', 'benjamin_bluemchen'),
      ('bibi blocksberg', 'bibi_blocksberg'),
      ('conni', 'conni'),
      ('feuerwehrmann sam', 'feuerwehrmann_sam'),
      ('fünf freunde', 'fuenf_freunde'),
      ('lego ninjago', 'lego_ninjago'),
      ('paw patrol', 'paw_patrol'),
      ('peppa pig', 'peppa_pig_hoerspiele'),
      ('pumuckl', 'pumuckl'),
      ('yakari', 'yakari'),
    ]) {
      test('$id stays first while you type "$title"', () {
        final firsts = {
          for (var end = 3; end <= title.length; end++)
            title.substring(0, end):
                search.search(title.substring(0, end)).firstOrNull?.id,
        };
        expect(firsts, {for (final typed in firsts.keys) typed: id});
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
