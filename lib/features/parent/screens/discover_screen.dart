import 'dart:async' show Timer;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:lauschi/core/ard/ard_image.dart';
import 'package:lauschi/core/ard/ard_models.dart';
import 'package:lauschi/core/ard/ard_providers.dart';
import 'package:lauschi/core/ard/featured_shows.dart';
import 'package:lauschi/core/catalog/title_search.dart';
import 'package:lauschi/core/log.dart';
import 'package:lauschi/core/router/app_router.dart';
import 'package:lauschi/core/theme/app_theme.dart';
import 'package:lauschi/features/parent/screens/browse_catalog/widgets/catalog_helpers.dart';
import 'package:lauschi/features/parent/widgets/ard_episode_row.dart';
import 'package:lauschi/features/parent/widgets/catalog_search_field.dart';
import 'package:lauschi/features/parent/widgets/featured_section.dart';
import 'package:lauschi/features/tiles/widgets/tile_card.dart';

/// Browse ARD Sounds kids content. Featured items on top, then the
/// full kids show grid below. A search replaces both with the shows and
/// episodes it finds.
///
/// When [embedded] is true, returns just the body content without
/// Scaffold/AppBar (for use inside tabbed containers).
class DiscoverScreen extends ConsumerStatefulWidget {
  const DiscoverScreen({
    super.key,
    this.embedded = false,
    this.autoAssignTileId,
  });

  final bool embedded;

  /// When set, episodes added from show detail screens go directly
  /// to this tile instead of creating a group by show title.
  final String? autoAssignTileId;

  @override
  ConsumerState<DiscoverScreen> createState() => _DiscoverScreenState();
}

class _DiscoverScreenState extends ConsumerState<DiscoverScreen>
    with AutomaticKeepAliveClientMixin {
  /// Keeps the search when you switch to another tab and back.
  @override
  bool get wantKeepAlive => widget.embedded;

  final _searchController = TextEditingController();
  final _searchFocusNode = FocusNode();
  Timer? _debounce;

  /// What the results are for, empty when all shows are listed. It follows
  /// the text field once you stop typing.
  String _query = '';

  @override
  void dispose() {
    _debounce?.cancel();
    _searchController.dispose();
    _searchFocusNode.dispose();
    super.dispose();
  }

  void _onSearchChanged(String text) {
    _debounce?.cancel();
    final query = text.trim();
    if (query.isEmpty) {
      setState(() => _query = '');
      return;
    }
    _debounce = Timer(
      const Duration(milliseconds: 400),
      () => setState(() => _query = query),
    );
  }

  void _clearSearch() {
    _searchController.clear();
    _searchFocusNode.unfocus();
    _onSearchChanged('');
  }

  @override
  Widget build(BuildContext context) {
    super.build(context); // Required for AutomaticKeepAliveClientMixin

    // Log a failed featured load once per transition, not on every rebuild
    // (the error builder below runs on every frame it's shown).
    ref.listen(featuredItemsProvider, (prev, next) {
      if (next is AsyncError && prev is! AsyncError) {
        Log.error('Discover', 'Featured items failed', exception: next.error);
      }
    });

    final showsAsync = ref.watch(ardKidsShowsProvider);
    final featuredAsync = ref.watch(featuredItemsProvider);

    final content = showsAsync.when(
      // Riverpod tries again on its own. Show the error meanwhile.
      skipLoadingOnReload: true,
      loading: () => const Center(child: CircularProgressIndicator()),
      error:
          (e, _) => Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(
                  Icons.cloud_off_rounded,
                  color: AppColors.textSecondary,
                  size: 48,
                ),
                const SizedBox(height: AppSpacing.md),
                const Text(
                  'ARD Sounds nicht erreichbar',
                  style: TextStyle(
                    fontFamily: 'Nunito',
                    color: AppColors.textSecondary,
                  ),
                ),
                const SizedBox(height: AppSpacing.sm),
                TextButton(
                  key: const Key('discover_retry'),
                  onPressed: () {
                    ref
                      ..invalidate(ardKidsShowsProvider)
                      ..invalidate(featuredItemsProvider);
                  },
                  child: const Text('Erneut versuchen'),
                ),
              ],
            ),
          ),
      data: (shows) {
        if (shows.isEmpty) {
          return const Center(
            child: Text(
              'Keine Sendungen gefunden.',
              style: TextStyle(color: AppColors.textSecondary),
            ),
          );
        }

        if (_query.isNotEmpty) {
          return _SearchResults(
            key: ValueKey(_query),
            query: _query,
            shows: shows,
            autoAssignTileId: widget.autoAssignTileId,
          );
        }

        return CustomScrollView(
          key: const PageStorageKey('ard-shows'),
          slivers: [
            // Featured section (loads independently)
            SliverToBoxAdapter(
              child: featuredAsync.when(
                loading:
                    () => const Padding(
                      padding: EdgeInsets.all(AppSpacing.lg),
                      child: Center(child: CircularProgressIndicator()),
                    ),
                error: (_, _) => const SizedBox.shrink(),
                data: (featured) {
                  if (featured.isEmpty) return const SizedBox.shrink();

                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      FeaturedHeroCard(item: featured.first),
                      const SizedBox(height: AppSpacing.lg),
                      if (featured.length > 1)
                        FeaturedScrollSection(items: featured.sublist(1)),
                      const SizedBox(height: AppSpacing.lg),
                    ],
                  );
                },
              ),
            ),

            const _SectionLabel('ALLE SENDUNGEN'),
            _ShowGrid(shows: shows, autoAssignTileId: widget.autoAssignTileId),

            const SliverToBoxAdapter(
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  AppSpacing.screenH,
                  AppSpacing.lg,
                  AppSpacing.screenH,
                  AppSpacing.xl,
                ),
                child: Text(
                  'Inhalte von ARD Sounds',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontFamily: 'Nunito',
                    fontSize: 11,
                    color: AppColors.textHint,
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );

    // Held sideways, the system navigation sits at the left or right edge.
    final body = SafeArea(
      top: false,
      bottom: false,
      child: Column(
        children: [
          CatalogSearchField(
            controller: _searchController,
            focusNode: _searchFocusNode,
            hintText: 'Sendung oder Folge suchen…',
            onChanged: _onSearchChanged,
            onClear: _clearSearch,
          ),
          Expanded(child: content),
        ],
      ),
    );

    if (widget.embedded) {
      // A Material, since the episodes paint their tap effect on it.
      return Material(color: AppColors.parentBackground, child: body);
    }

    return Scaffold(
      backgroundColor: AppColors.parentBackground,
      appBar: AppBar(
        backgroundColor: AppColors.parentBackground,
        title: const Text('Entdecken'),
      ),
      body: body,
    );
  }
}

/// Shows whose title matches [query], and episodes of any kids show below.
///
/// The shows need no network, so they show right away and stay when ARD can't
/// be reached.
class _SearchResults extends ConsumerWidget {
  const _SearchResults({
    required this.query,
    required this.shows,
    super.key,
    this.autoAssignTileId,
  });

  final String query;
  final List<ArdProgramSet> shows;
  final String? autoAssignTileId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final matchingShows = TitleSearch(
      shows,
      title: (show) => show.title,
    ).search(query);
    final showsById = {for (final show in shows) show.id: show};
    final episodesAsync = ref.watch(ardEpisodeSearchProvider(query));

    return CustomScrollView(
      slivers: [
        if (matchingShows.isNotEmpty) ...[
          const _SectionLabel('SENDUNGEN'),
          _ShowGrid(shows: matchingShows, autoAssignTileId: autoAssignTileId),
        ],
        ...episodesAsync.when(
          // Riverpod tries again on its own. Show the error meanwhile.
          skipLoadingOnReload: true,
          loading:
              () => const [
                SliverToBoxAdapter(
                  child: Padding(
                    padding: EdgeInsets.all(AppSpacing.xl),
                    child: Center(child: CircularProgressIndicator()),
                  ),
                ),
              ],
          error:
              (_, _) => [
                SliverToBoxAdapter(
                  child: _SearchMessage(
                    'Folgen konnten nicht geladen werden',
                    onRetry:
                        () => ref.invalidate(ardEpisodeSearchProvider(query)),
                  ),
                ),
              ],
          data:
              (episodes) => [
                if (episodes.isNotEmpty) ...[
                  const _SectionLabel('FOLGEN'),
                  SliverList.builder(
                    itemCount: episodes.length,
                    itemBuilder: (context, index) {
                      final item = episodes[index];
                      final show = showsById[item.programSetId];
                      if (show == null) return const SizedBox.shrink();
                      return ArdEpisodeRow(
                        key: ValueKey(item.id),
                        item: item,
                        show: show,
                        showsShowTitle: true,
                        autoAssignTileId: autoAssignTileId,
                        onAdded:
                            () =>
                                ScaffoldMessenger.of(context)
                                  ..clearSnackBars()
                                  ..showSnackBar(
                                    SnackBar(
                                      content: Text(
                                        '${item.displayTitle} hinzugefügt',
                                      ),
                                    ),
                                  ),
                      );
                    },
                  ),
                ] else if (matchingShows.isEmpty)
                  SliverToBoxAdapter(
                    child: _SearchMessage('Nichts gefunden für »$query«.'),
                  ),
              ],
        ),
        const SliverPadding(padding: EdgeInsets.only(bottom: AppSpacing.xxl)),
      ],
    );
  }
}

class _SearchMessage extends StatelessWidget {
  const _SearchMessage(this.text, {this.onRetry});

  final String text;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(AppSpacing.xl),
      child: Column(
        children: [
          Text(
            text,
            textAlign: TextAlign.center,
            style: const TextStyle(
              fontFamily: 'Nunito',
              color: AppColors.textSecondary,
            ),
          ),
          if (onRetry != null)
            TextButton(
              onPressed: onRetry,
              child: const Text('Erneut versuchen'),
            ),
        ],
      ),
    );
  }
}

class _SectionLabel extends StatelessWidget {
  const _SectionLabel(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return SliverToBoxAdapter(
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.screenH,
          vertical: AppSpacing.sm,
        ),
        child: Text(
          text,
          style: const TextStyle(
            fontFamily: 'Nunito',
            fontSize: 12,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.8,
            color: AppColors.textSecondary,
          ),
        ),
      ),
    );
  }
}

class _ShowGrid extends StatelessWidget {
  const _ShowGrid({required this.shows, this.autoAssignTileId});

  final List<ArdProgramSet> shows;
  final String? autoAssignTileId;

  @override
  Widget build(BuildContext context) {
    return SliverPadding(
      padding: const EdgeInsets.symmetric(horizontal: _gridPadding),
      sliver: SliverGrid(
        gridDelegate: const _ShowGridDelegate(),
        delegate: SliverChildBuilderDelegate(
          (context, index) =>
              _ShowCard(show: shows[index], autoAssignTileId: autoAssignTileId),
          childCount: shows.length,
        ),
      ),
    );
  }
}

/// Space at the sides of the show grid.
const _gridPadding = AppSpacing.md;

/// [parentGridColumns] columns for the grid's width with its padding, as
/// the tile grid counts them. It counts them at layout, where a
/// [SliverLayoutBuilder] would build the grid, and every card in it, again
/// on each scroll frame.
class _ShowGridDelegate extends SliverGridDelegate {
  const _ShowGridDelegate();

  @override
  SliverGridLayout getLayout(SliverConstraints constraints) =>
      SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: parentGridColumns(
          constraints.crossAxisExtent + 2 * _gridPadding,
        ),
        mainAxisSpacing: AppSpacing.md,
        crossAxisSpacing: AppSpacing.md,
        childAspectRatio: 0.7,
      ).getLayout(constraints);

  @override
  bool shouldRelayout(_ShowGridDelegate oldDelegate) => false;
}

class _ShowCard extends StatelessWidget {
  const _ShowCard({required this.show, this.autoAssignTileId});

  final ArdProgramSet show;
  final String? autoAssignTileId;

  @override
  Widget build(BuildContext context) {
    final imageUrl = ardImageUrl(show.imageUrl, width: 300);
    final broadcaster = show.organizationName ?? show.publisher;
    final count = show.numberOfElements;
    final folgen = '$count ${count == 1 ? 'Folge' : 'Folgen'}';
    final subtitle = broadcaster != null ? '$broadcaster · $folgen' : folgen;

    return GestureDetector(
      onTap:
          () => context.push(
            AppRoutes.parentDiscoverShow(show.id, tileId: autoAssignTileId),
          ),
      child: Column(
        children: [
          Expanded(
            child: ClipRRect(
              borderRadius: const BorderRadius.all(AppRadius.card),
              child:
                  imageUrl != null
                      ? CachedNetworkImage(
                        imageUrl: imageUrl,
                        fit: BoxFit.cover,
                        memCacheWidth: 400,
                        width: double.infinity,
                        height: double.infinity,
                        placeholder:
                            (_, _) => CatalogPlaceholder(
                              title: show.title,
                              icon: Icons.radio_rounded,
                            ),
                        errorWidget:
                            (_, _, _) => CatalogPlaceholder(
                              title: show.title,
                              icon: Icons.radio_rounded,
                            ),
                      )
                      : CatalogPlaceholder(
                        title: show.title,
                        icon: Icons.radio_rounded,
                      ),
            ),
          ),
          TileLabel(title: show.title, subtitle: subtitle),
        ],
      ),
    );
  }
}
