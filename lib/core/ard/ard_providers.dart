import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lauschi/core/ard/ard_api.dart';
import 'package:lauschi/core/ard/ard_models.dart';

/// All kids shows (programSets on the "Für Kinder" page).
final ardKidsShowsProvider = FutureProvider.autoDispose<List<ArdProgramSet>>(
  (ref) => ref.watch(ardApiProvider).getKidsShows(),
);

/// Single programSet by ID.
final ardShowDetailProvider = FutureProvider.autoDispose
    .family<ArdProgramSet?, String>(
      (ref, showId) => ref.watch(ardApiProvider).getProgramSet(showId),
    );

/// Episodes for a show (first page).
final ardShowEpisodesProvider = FutureProvider.autoDispose
    .family<ArdItemPage, String>(
      (ref, showId) => ref.watch(ardApiProvider).getItems(programSetId: showId),
    );

/// Provider URIs of all episodes of a show, also those past the first page.
final ardShowEpisodeUrisProvider = FutureProvider.autoDispose
    .family<Set<String>, String>(
      (ref, showId) => ref.watch(ardApiProvider).getEpisodeUris(showId),
    );

/// Episodes of the kids shows that match a query, best match first.
final ardEpisodeSearchProvider = FutureProvider.autoDispose
    .family<List<ArdItem>, String>((ref, query) async {
      final api = ref.watch(ardApiProvider);
      final shows = await ref.watch(ardKidsShowsProvider.future);
      final showIds = [for (final show in shows) show.id];
      return await api.searchEpisodes(query, showIds: showIds);
    });
