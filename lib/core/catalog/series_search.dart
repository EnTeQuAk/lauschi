import 'dart:math';

import 'package:lauschi/core/catalog/catalog_service.dart';

/// Finds catalog series by title or alias, the way parents type them.
///
/// Nobody types "Käpt'n Sharky" or "Die drei ???" exactly as the catalog
/// writes them, so titles and queries are compared in a plain form without
/// punctuation, case or umlauts. Typos only count when nothing matches the
/// query as typed, which keeps a similar title from showing up next to the
/// one you meant.
class SeriesSearch {
  SeriesSearch(List<CatalogSeries> series)
    : _entries = [
        for (final s in series)
          (
            series: s,
            names: [
              ..._names(s.title, isAlias: false),
              for (final alias in s.aliases) ..._names(alias, isAlias: true),
            ],
          ),
      ];

  final List<({CatalogSeries series, List<_Name> names})> _entries;

  /// The series that match [query], best match first. Equal matches keep the
  /// order of the catalog.
  ///
  /// [where] limits the search to the series you can show. Filtering the result
  /// instead would leave out typo matches, because a series that is then
  /// dropped may be the only one that matches as typed.
  List<CatalogSeries> search(
    String query, {
    bool Function(CatalogSeries series)? where,
  }) {
    final text = _plain(query, _umlautsAsTwoLetters);
    if (text.isEmpty) return [];
    final words = text.split(' ');

    final matches = _ranked((name) => _rank(name, text, words), where);
    if (matches.isNotEmpty) return matches;
    return _ranked((name) => _rankWithTypos(name, words), where);
  }

  /// The series with a name that [rank] gives a number, lowest first.
  List<CatalogSeries> _ranked(
    int? Function(_Name name) rank,
    bool Function(CatalogSeries series)? where,
  ) {
    final byRank = <int, List<CatalogSeries>>{};
    for (final entry in _entries) {
      if (where != null && !where(entry.series)) continue;
      final ranks = entry.names.map(rank).nonNulls;
      if (ranks.isEmpty) continue;
      (byRank[ranks.reduce(min)] ??= []).add(entry.series);
    }
    return [for (final rank in byRank.keys.toList()..sort()) ...byRank[rank]!];
  }
}

/// A title or alias in its plain form.
typedef _Name =
    ({String text, String withoutSpaces, List<String> words, bool isAlias});

/// The usual way to write umlauts without an umlaut key.
const _umlautsAsTwoLetters = {'ä': 'ae', 'ö': 'oe', 'ü': 'ue'};

/// What's left when you just leave out the dots.
const _umlautsAsOneLetter = {'ä': 'a', 'ö': 'o', 'ü': 'u'};

/// Punctuation that people say out loud, so they also type it as a word.
const _spokenPunctuation = {
  '???': ' fragezeichen ',
  '!!!': ' ausrufezeichen ',
  '&': ' und ',
};

/// iPhone keyboards type the curly one by default.
final _apostrophes = RegExp("['’‘`´]");
final _otherPunctuation = RegExp(r'[^\p{L}\p{N}]+', unicode: true);

/// [text] in lower case, as plain words with one space between them.
String _plain(String text, Map<String, String> umlauts) {
  var plain = text.toLowerCase();
  for (final replacements in [_spokenPunctuation, umlauts]) {
    replacements.forEach((from, to) => plain = plain.replaceAll(from, to));
  }
  return plain
      .replaceAll('ß', 'ss')
      .replaceAll(_apostrophes, '')
      .replaceAll(_otherPunctuation, ' ')
      .trim();
}

/// The plain forms of [name], two of them when it has an umlaut.
///
/// A query only gets the two-letter form. Turning "ue" into "u" instead would
/// be one form less, but it also shortens words like "Abenteuer", and a half
/// typed "abente" would then find nothing.
List<_Name> _names(String name, {required bool isAlias}) => [
  for (final text in {
    _plain(name, _umlautsAsTwoLetters),
    _plain(name, _umlautsAsOneLetter),
  })
    (
      text: text,
      withoutSpaces: text.replaceAll(' ', ''),
      words: text.split(' '),
      isAlias: isAlias,
    ),
];

/// How well [name] matches a query without typos, lower is better. Null when
/// it doesn't.
///
/// Titles come before aliases, because a spin-off often has an alias that
/// starts with a word from the middle of the main series' title, like "Rabe
/// Socke Hörbuch". Only an alias typed in full counts nearly as much as a title.
int? _rank(_Name name, String query, List<String> queryWords) {
  final isAlias = name.isAlias;
  if (name.text == query) return isAlias ? 1 : 0;
  if (name.text.startsWith(query)) return isAlias ? 4 : 2;
  if (queryWords.every(name.words.contains)) return isAlias ? 5 : 3;
  if (queryWords.every(name.text.contains) ||
      name.withoutSpaces.contains(query.replaceAll(' ', ''))) {
    return isAlias ? 7 : 6;
  }
  return null;
}

/// Like [_rank], for a query that may have typos. Every word of it has to be a
/// word of [name] or the start of one, and whole words come first.
int? _rankWithTypos(_Name name, List<String> queryWords) {
  bool isWord(String typed) => name.words.any((word) => _isTypoOf(typed, word));
  bool isStart(String typed) =>
      name.words.any((word) => word.startsWith(typed));

  if (queryWords.every(isWord)) return 0;
  if (queryWords.every((typed) => isStart(typed) || isWord(typed))) return 1;
  return null;
}

/// Whether [typed] is [word], give or take a typo or two.
///
/// Short words get no typos, since "Sam" and "Tom" are nearly the same word,
/// and so are "Maus" and "aus".
bool _isTypoOf(String typed, String word) {
  final allowed = switch (min(typed.length, word.length)) {
    < 4 => 0,
    < 8 => 1,
    _ => 2,
  };
  if ((typed.length - word.length).abs() > allowed) return false;
  return _typosBetween(typed, word) <= allowed;
}

/// The number of missing, extra, wrong or swapped letters between [a] and
/// [b], also known as the optimal string alignment distance.
/// See https://en.wikipedia.org/wiki/Damerau%E2%80%93Levenshtein_distance
int _typosBetween(String a, String b) {
  final typos = [
    for (var i = 0; i <= a.length; i++)
      [
        for (var j = 0; j <= b.length; j++)
          if (i == 0) j else i,
      ],
  ];
  for (var i = 1; i <= a.length; i++) {
    for (var j = 1; j <= b.length; j++) {
      final missingOrExtra = min(typos[i - 1][j], typos[i][j - 1]) + 1;
      final sameOrWrong = typos[i - 1][j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1);
      typos[i][j] = min(missingOrExtra, sameOrWrong);

      final swapped =
          i > 1 && j > 1 && a[i - 1] == b[j - 2] && a[i - 2] == b[j - 1];
      if (swapped) {
        typos[i][j] = min(typos[i][j], typos[i - 2][j - 2] + 1);
      }
    }
  }
  return typos[a.length][b.length];
}
