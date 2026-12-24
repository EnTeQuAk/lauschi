import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:lauschi/core/ard/ard_config.dart';
import 'package:lauschi/core/ard/ard_models.dart';
import 'package:lauschi/core/catalog/title_search.dart';
import 'package:lauschi/core/log.dart';
import 'package:lauschi/core/telemetry/telemetry.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'ard_api.g.dart';

const _tag = 'ArdApi';

/// How many ids one [ArdApi.getPublishDates] call takes.
const publishDatesBatchSize = 100;

/// How many episodes each half of [ArdApi.searchEpisodes] asks for. ARD takes
/// up to 300, but then it sometimes needs several seconds.
const _searchPageSize = 100;

/// How many episodes [ArdApi.getEpisodeUris] reads at once. ARD has no next
/// page after one with 300, its maximum.
const _idPageSize = 200;

/// Standard fields included in all Item queries.
const _itemFields = '''
  id title titleClean duration publishDate endDate
  episodeNumber isPublished groupId
  image { url url1X1 }
  programSet { id title }
  group { title type count }
  audios { url mimeType }
''';

/// Fields included in all ProgramSet queries.
const _showFields = '''
  id title synopsis description showType numberOfElements
  lastItemAdded feedUrl
  image { url url1X1 }
  publicationService {
    title brandingColor
    organization { name }
  }
''';

/// Client for the ARD Sounds GraphQL API. It still lives at
/// api.ardaudiothek.de, after the service's name until March 2026.
///
/// No authentication required. All queries are POST to /graphql.
/// See https://api.ardaudiothek.de/graphiql for the schema explorer.
class ArdApi {
  /// [adapter] replaces the HTTP transport in tests; base options and
  /// interceptors stay owned by this constructor either way.
  ArdApi({@visibleForTesting HttpClientAdapter? adapter})
    : _dio = Dio(
        BaseOptions(
          baseUrl: 'https://api.ardaudiothek.de',
          connectTimeout: const Duration(seconds: 10),
          receiveTimeout: const Duration(seconds: 15),
        ),
      ) {
    telemetry.instrument(_dio);
    if (adapter != null) _dio.httpClientAdapter = adapter;
  }

  final Dio _dio;

  /// The shows on ARD's "Für Kinder" page, most episodes first.
  ///
  /// The page's own list is the complete one. Filtering all shows by
  /// `editorialCategoryId` leaves out many, since newer shows don't have it.
  Future<List<ArdProgramSet>> getKidsShows() async {
    Log.debug(_tag, 'Fetching kids shows');
    final data = await _graphql(
      '''
      query KidsShows(\$id: ID!) {
        editorialCategory(id: \$id) {
          sections {
            type
            nodes { ... on ProgramSet { $_showFields } }
          }
        }
      }
    ''',
      variables: {'id': ArdConfig.kidsCategoryId},
    );

    final page = data?['editorialCategory'] as Map<String, dynamic>? ?? {};
    final sections =
        (page['sections'] as List<dynamic>? ?? [])
            .whereType<Map<String, dynamic>>();
    final shows = [
      for (final section in sections)
        if (section['type'] == 'program_sets')
          for (final node in _nodes(section)) ArdProgramSet.fromJson(node),
    ];
    final withEpisodes =
        shows.where((show) => show.numberOfElements > 0).toList()
          ..sort((a, b) => b.numberOfElements.compareTo(a.numberOfElements));
    Log.info(
      _tag,
      'Kids shows fetched',
      data: {'count': '${withEpisodes.length}'},
    );
    return withEpisodes;
  }

  /// Get a single programSet by ID.
  Future<ArdProgramSet?> getProgramSet(String id) async {
    Log.debug(_tag, 'Fetching program set', data: {'id': id});
    final data = await _graphql(
      '''
      query ProgramSet(\$id: ID!) {
        programSet(id: \$id) {
          $_showFields
        }
      }
    ''',
      variables: {'id': id},
    );

    final node = data?['programSet'] as Map<String, dynamic>?;
    if (node == null) return null;
    return ArdProgramSet.fromJson(node);
  }

  /// Get episodes for a show, with pagination.
  Future<ArdItemPage> getItems({
    required String programSetId,
    int first = 50,
    String? after,
    bool publishedOnly = true,
  }) async {
    Log.debug(
      _tag,
      'Fetching items',
      data: {
        'programSetId': programSetId,
        'first': '$first',
        if (after != null) 'after': after,
      },
    );
    // All dynamic values passed as GraphQL variables to prevent injection.
    // programSetId is Int in the ARD schema (IntFilter), not String.
    final data = await _graphql(
      '''
      query Items(\$first: Int!, \$after: Cursor, \$programSetId: Int!) {
        items(
          first: \$first,
          after: \$after,
          filter: {
            programSetId: { equalTo: \$programSetId },
            isPublished: { equalTo: true }
          },
          orderBy: PUBLISH_DATE_DESC
        ) {
          nodes { $_itemFields }
          pageInfo { hasNextPage endCursor }
          totalCount
        }
      }
    ''',
      variables: {
        'first': first,
        'programSetId': int.parse(programSetId),
        if (after != null) 'after': after,
      },
    );

    final items = data?['items'] as Map<String, dynamic>? ?? {};
    final nodes = _nodes(items);
    final pageInfo = items['pageInfo'] as Map<String, dynamic>? ?? {};

    final result = ArdItemPage(
      items: nodes.map(ArdItem.fromJson).toList(),
      hasNextPage: pageInfo['hasNextPage'] as bool? ?? false,
      endCursor: pageInfo['endCursor'] as String?,
      totalCount: items['totalCount'] as int? ?? 0,
    );
    Log.debug(
      _tag,
      'Items fetched',
      data: {
        'programSetId': programSetId,
        'fetched': '${result.items.length}',
        'total': '${result.totalCount}',
        'hasMore': '${result.hasNextPage}',
      },
    );
    return result;
  }

  /// Look up a single item by ID. Returns null if not found or no audio.
  Future<ArdItem?> getItem(String itemId) async {
    Log.debug(_tag, 'Fetching item', data: {'itemId': itemId});
    final data = await _graphql(
      '''
      query Item(\$id: ID!) {
        item(id: \$id) { $_itemFields }
      }
    ''',
      variables: {'id': itemId},
    );

    final node = data?['item'] as Map<String, dynamic>?;
    if (node == null) return null;
    final item = ArdItem.fromJson(node);
    // An item with no playable audio is useless to a player; treat it as
    // not found so callers never get an unplayable ArdItem.
    if (item.bestAudioUrl == null) return null;
    return item;
  }

  /// Publish dates of the episodes with [itemIds], in one request. Ids ARD
  /// doesn't know (any more) are missing from the result. Keep a call to
  /// [publishDatesBatchSize] ids, the most one page returns.
  ///
  /// Throws [ArdApiException] when the answer has no items list at all, so
  /// a caller can tell it from ARD knowing none of the ids.
  Future<Map<String, DateTime>> getPublishDates(List<String> itemIds) async {
    // ARD's id filter takes integers, and its ids are numbers.
    final ids = itemIds.map(int.tryParse).whereType<int>().toList();
    if (ids.isEmpty) return {};
    final data = await _graphql(
      r'''
      query PublishDates($ids: [Int!]!, $first: Int!) {
        items(filter: { id: { in: $ids } }, first: $first) {
          nodes { id publishDate }
        }
      }
    ''',
      variables: {'ids': ids, 'first': ids.length},
    );
    if (data?['items'] is! Map<String, dynamic>) {
      Log.warn(_tag, 'Publish dates answer without items');
      throw const ArdApiException('No items in the publish dates answer');
    }

    return {
      for (final node in _extractNodes(data, 'items'))
        if (parseArdDateTime(node['publishDate']) case final date?)
          '${node['id']}': date,
    };
  }

  /// For each episode in [itemIds], in one request: the multi-part story it
  /// belongs to (ARD's group id) and whether its show plays latest first
  /// (see [ArdProgramSet.playsLatestFirst]). Ids ARD doesn't know (any
  /// more) are missing from the result. Keep a call to
  /// [publishDatesBatchSize] ids, the most one page returns.
  ///
  /// Throws [ArdApiException] when the answer has no items list at all, so
  /// a caller can tell it from ARD knowing none of the ids.
  Future<Map<String, ({String? storyId, bool latestFirst})>> getStoryOrder(
    List<String> itemIds,
  ) async {
    final ids = itemIds.map(int.tryParse).whereType<int>().toList();
    if (ids.isEmpty) return {};
    final data = await _graphql(
      r'''
      query StoryOrder($ids: [Int!]!, $first: Int!) {
        items(filter: { id: { in: $ids } }, first: $first) {
          nodes { id groupId programSet { showType } }
        }
      }
    ''',
      variables: {'ids': ids, 'first': ids.length},
    );
    if (data?['items'] is! Map<String, dynamic>) {
      Log.warn(_tag, 'Story order answer without items');
      throw const ArdApiException('No items in the story order answer');
    }

    return {
      for (final node in _extractNodes(data, 'items'))
        '${node['id']}': (
          storyId: node['groupId'] as String?,
          latestFirst:
              (node['programSet'] as Map<String, dynamic>?)?['showType'] ==
              ArdProgramSet.infiniteSeries,
        ),
    };
  }

  /// The provider URIs of all episodes of a show that have audio.
  ///
  /// Asks for nothing but ids and audio, so even a show with 1,000 episodes
  /// takes about two seconds.
  Future<Set<String>> getEpisodeUris(String showId) async {
    final uris = <String>{};
    String? cursor;
    do {
      final data = await _graphql(
        r'''
        query EpisodeIds($showId: Int!, $first: Int!, $after: Cursor) {
          items(
            first: $first,
            after: $after,
            filter: {
              programSetId: { equalTo: $showId },
              isPublished: { equalTo: true }
            },
            orderBy: PUBLISH_DATE_DESC
          ) {
            nodes { id audios { url mimeType } }
            pageInfo { hasNextPage endCursor }
          }
        }
      ''',
        variables: {
          'showId': int.parse(showId),
          'first': _idPageSize,
          if (cursor != null) 'after': cursor,
        },
      );
      for (final node in _extractNodes(data, 'items')) {
        final item = ArdItem.fromJson(node);
        if (item.bestAudioUrl != null) uris.add(item.providerUri);
      }
      final items = data?['items'] as Map<String, dynamic>? ?? {};
      final pageInfo = items['pageInfo'] as Map<String, dynamic>? ?? {};
      cursor =
          pageInfo['hasNextPage'] == true
              ? pageInfo['endCursor'] as String?
              : null;
    } while (cursor != null);
    return uris;
  }

  /// Search the episodes of the shows with [showIds].
  ///
  /// This asks ARD twice in one request, because neither answer is enough.
  /// Its search copes with typos and reads descriptions, but it covers all of
  /// ARD, so other shows crowd out many of ours. The title filter finds every
  /// title of our shows that has all the words, but only as typed. Episodes with a matching title
  /// come first, the best match on top.
  Future<List<ArdItem>> searchEpisodes(
    String query, {
    required List<String> showIds,
  }) async {
    final data = await _graphql(
      '''
      query SearchEpisodes(\$query: String!, \$words: [ItemFilter!]!, \$showIds: [Int!]!, \$first: Int!) {
        search(query: \$query, limit: \$first, type: Items) {
          items { nodes { ... on Item { $_itemFields } } }
        }
        items(
          first: \$first,
          filter: {
            and: \$words,
            programSetId: { in: \$showIds },
            isPublished: { equalTo: true }
          },
          orderBy: PUBLISH_DATE_DESC
        ) {
          nodes { $_itemFields }
        }
      }
    ''',
      variables: {
        'query': query,
        'words': [
          for (final word in query.split(RegExp(r'\s+')))
            {
              'title': {'includesInsensitive': word},
            },
        ],
        'showIds': showIds.map(int.parse).toList(),
        'first': _searchPageSize,
      },
    );

    final search = data?['search'] as Map<String, dynamic>?;
    final byId = <String, ArdItem>{};
    for (final node in [
      ..._extractNodes(search, 'items'),
      ..._extractNodes(data, 'items'),
    ]) {
      final item = ArdItem.fromJson(node);
      if (!showIds.contains(item.programSetId)) continue;
      if (item.bestAudioUrl == null) continue;
      byId.putIfAbsent(item.id, () => item);
    }
    final matches = TitleSearch(
      byId.values,
      title: (item) => item.title,
    ).search(query);
    final episodes = {...matches, ...byId.values}.toList();
    Log.info(
      _tag,
      'Episode search',
      data: {'query': query, 'results': '${episodes.length}'},
    );
    return episodes;
  }

  /// Execute a GraphQL query.
  Future<Map<String, dynamic>?> _graphql(
    String query, {
    Map<String, dynamic>? variables,
  }) async {
    try {
      // Decode as dynamic, not Map<String, dynamic>: a 200 carrying a JSON
      // array or an HTML error page would fail Dio's cast to Map, which it
      // wraps as a DioException surfacing as a spurious "Network error".
      // An unexpected shape is treated as no data instead.
      final response = await _dio.post<dynamic>(
        '/graphql',
        data: {'query': query, if (variables != null) 'variables': variables},
      );

      final body = response.data;
      if (body is! Map<String, dynamic>) return null;

      final errors = body['errors'] as List<dynamic>?;
      if (errors != null && errors.isNotEmpty) {
        final firstError = errors.first as Map<String, dynamic>;
        final message = firstError['message'] as String? ?? 'Unknown error';
        Log.error(_tag, 'GraphQL error', data: {'message': message});
        throw ArdApiException(message);
      }

      return body['data'] as Map<String, dynamic>?;
    } on DioException catch (e) {
      // Connection errors (no internet, DNS failure) are expected in
      // offline/airplane mode — log at warn, not error.
      if (e.type == DioExceptionType.connectionError ||
          e.type == DioExceptionType.connectionTimeout) {
        Log.warn(
          _tag,
          'Network unavailable',
          data: {'url': e.requestOptions.uri.host},
        );
        throw const ArdApiException(
          'Keine Internetverbindung',
          isNetworkError: true,
        );
      }
      Log.error(_tag, 'Request failed', exception: e);
      throw ArdApiException(
        e.message ?? 'Network error',
        statusCode: e.response?.statusCode,
      );
    }
  }

  List<Map<String, dynamic>> _extractNodes(
    Map<String, dynamic>? data,
    String field,
  ) => _nodes(data?[field] as Map<String, dynamic>?);

  List<Map<String, dynamic>> _nodes(Map<String, dynamic>? container) =>
      (container?['nodes'] as List<dynamic>? ?? [])
          .whereType<Map<String, dynamic>>()
          .toList();
}

/// Exception thrown by the ARD Sounds API client.
class ArdApiException implements Exception {
  const ArdApiException(
    this.message, {
    this.statusCode,
    this.isNetworkError = false,
  });

  final String message;
  final int? statusCode;

  /// True for transient connectivity issues (DNS, timeout).
  /// Callers can suppress Sentry reporting for these.
  final bool isNetworkError;

  @override
  String toString() => 'ArdApiException: $message (status: $statusCode)';
}

@Riverpod(keepAlive: true)
ArdApi ardApi(Ref ref) => ArdApi();
