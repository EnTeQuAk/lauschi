import 'dart:async' show unawaited;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lauschi/core/ard/ard_models.dart';
import 'package:lauschi/core/ard/ard_providers.dart';
import 'package:lauschi/core/database/content_importer.dart';
import 'package:lauschi/core/database/tile_item_repository.dart';
import 'package:lauschi/core/log.dart';
import 'package:lauschi/core/theme/app_theme.dart';
import 'package:lauschi/features/parent/screens/ard_show_detail/widgets/ard_show_header.dart';
import 'package:lauschi/features/parent/screens/ard_show_detail/widgets/ard_show_meta.dart';
import 'package:lauschi/features/parent/widgets/ard_episode_row.dart';

const _tag = 'ArdShowDetailScreen';

// Multi-part grouping is now handled via item.group from the API.

/// Extra data passed through go_router to [ArdShowDetailScreen] from the
/// featured section. It's only for show, since go_router drops it when
/// the PIN screen sends the parent back. The tile to fill goes in the URL
/// (see `AppRoutes.parentDiscoverShow`).
class ShowDetailExtra {
  const ShowDetailExtra({this.highlightEpisodeUris});

  /// When set, these episodes are shown prominently at the top of
  /// the episode list (used when navigating from featured section).
  final List<String>? highlightEpisodeUris;
}

/// Detail screen for an ARD Sounds show. Lists episodes with
/// options to add individual episodes or all at once.
///
/// When [autoAssignTileId] is set, episodes are added directly to
/// that tile instead of creating a group by show title.
///
/// When [highlightEpisodeUris] is set, matching episodes are shown
/// at the top of the list with a "Featured" label.
class ArdShowDetailScreen extends ConsumerStatefulWidget {
  const ArdShowDetailScreen({
    required this.showId,
    super.key,
    this.autoAssignTileId,
    this.highlightEpisodeUris,
  });

  final String showId;
  final String? autoAssignTileId;
  final List<String>? highlightEpisodeUris;

  @override
  ConsumerState<ArdShowDetailScreen> createState() =>
      _ArdShowDetailScreenState();
}

class _ArdShowDetailScreenState extends ConsumerState<ArdShowDetailScreen> {
  /// Add all episodes from the show via the provider-based importer.
  void _addAll(ArdProgramSet show, List<ArdItem> items) {
    if (ref.read(contentImporterProvider).isImporting) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Import läuft bereits.')));
      return;
    }

    final page = ref
        .read(ardShowEpisodesProvider(widget.showId))
        .whenOrNull(data: (d) => d);

    unawaited(
      ref
          .read(contentImporterProvider.notifier)
          .importArdShow(
            showId: show.id,
            showTitle: show.title,
            showImageUrl: show.imageUrl,
            loadedItems: items,
            hasMorePages: page?.hasNextPage ?? false,
            endCursor: page?.endCursor,
            tileId: widget.autoAssignTileId,
            latestFirst: show.playsLatestFirst,
          ),
    );
  }

  bool _dialogShowing = false;

  void _dismissDialog() {
    if (_dialogShowing) {
      Navigator.of(context).pop();
      _dialogShowing = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final tileId = widget.autoAssignTileId;
    final addedUris = ref.watch(
      tileId == null
          ? existingItemUrisProvider
          : itemUrisInTileProvider(tileId),
    );
    final isImporting = ref.watch(
      contentImporterProvider.select((s) => s.isImporting),
    );
    final showAsync = ref.watch(ardShowDetailProvider(widget.showId));
    final episodesAsync = ref.watch(ardShowEpisodesProvider(widget.showId));

    ref.listen(contentImporterProvider, (_, next) {
      switch (next) {
        case ImportRunning() when !_dialogShowing:
          _dialogShowing = true;
          unawaited(
            showDialog<void>(
              context: context,
              barrierDismissible: false,
              builder: (_) => _ImportDialogView(),
            ).then((_) => _dialogShowing = false),
          );
        case ImportDone(:final added, :final showTitle):
          _dismissDialog();
          final label = added == 1 ? 'Folge' : 'Folgen';
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('$added $label zu $showTitle hinzugefügt')),
          );
          ref.read(contentImporterProvider.notifier).acknowledge();
        case ImportFailed(:final message):
          _dismissDialog();
          Log.warn(_tag, 'Import failed', data: {'message': message});
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Import fehlgeschlagen')),
          );
          ref.read(contentImporterProvider.notifier).acknowledge();
        case _:
          break;
      }
    });

    return Scaffold(
      backgroundColor: AppColors.parentBackground,
      body: showAsync.when(
        // Riverpod tries again on its own. Show the error meanwhile.
        skipLoadingOnReload: true,
        loading: () => const Center(child: CircularProgressIndicator()),
        error:
            (_, _) => Column(
              children: [
                AppBar(backgroundColor: AppColors.parentBackground),
                const Expanded(
                  child: Center(
                    child: Text('Sendung konnte nicht geladen werden'),
                  ),
                ),
              ],
            ),
        data: (show) {
          if (show == null) {
            return Column(
              children: [
                AppBar(
                  backgroundColor: AppColors.parentBackground,
                  title: const Text('Nicht gefunden'),
                ),
                const Expanded(
                  child: Center(child: Text('Sendung nicht gefunden.')),
                ),
              ],
            );
          }

          return episodesAsync.when(
            skipLoadingOnReload: true,
            loading: () => const Center(child: CircularProgressIndicator()),
            error:
                (_, _) => const Center(
                  child: Text('Folgen konnten nicht geladen werden'),
                ),
            data: (page) {
              final playable =
                  page.items.where((i) => i.bestAudioUrl != null).toList();

              // Separate highlighted episodes from the rest
              final highlightUris = widget.highlightEpisodeUris?.toSet() ?? {};
              final highlighted =
                  playable
                      .where((i) => highlightUris.contains(i.providerUri))
                      .toList();
              final others =
                  playable
                      .where((i) => !highlightUris.contains(i.providerUri))
                      .toList();

              return CustomScrollView(
                slivers: [
                  ArdShowHeader(show: show),

                  // Synopsis and duration badge
                  SliverToBoxAdapter(
                    child: ArdShowMeta(
                      show: show,
                      episodesAsync: episodesAsync,
                    ),
                  ),

                  // Featured episodes section (when navigating from featured tiles)
                  if (highlighted.isNotEmpty) ...[
                    SliverList(
                      delegate: SliverChildBuilderDelegate((context, index) {
                        final item = highlighted[index];
                        return ArdEpisodeRow(
                          key: ValueKey(item.id),
                          item: item,
                          show: show,
                          autoAssignTileId: widget.autoAssignTileId,
                          isFeatured: true,
                        );
                      }, childCount: highlighted.length),
                    ),
                  ],

                  // All other episodes
                  if (others.isNotEmpty || page.hasNextPage)
                    SliverList(
                      delegate: SliverChildBuilderDelegate(
                        (context, index) {
                          if (index == others.length && page.hasNextPage) {
                            return _TruncationNotice(
                              shown: highlighted.length + others.length,
                              total: page.totalCount,
                            );
                          }

                          final item = others[index];
                          return ArdEpisodeRow(
                            key: ValueKey(item.id),
                            item: item,
                            show: show,
                            autoAssignTileId: widget.autoAssignTileId,
                          );
                        },
                        childCount: others.length + (page.hasNextPage ? 1 : 0),
                      ),
                    ),
                ],
              );
            },
          );
        },
      ),
      bottomNavigationBar: episodesAsync.when(
        data: (page) {
          final loadedUris = {
            for (final item in page.items)
              if (item.bestAudioUrl != null) item.providerUri,
          };
          final allUris =
              page.hasNextPage
                  ? ref.watch(ardShowEpisodeUrisProvider(widget.showId)).value
                  : loadedUris;
          final missing = allUris?.difference(addedUris).length;
          if (missing == 0) return null;

          return _AddAllBar(
            missing: missing,
            isImporting: isImporting,
            onAddAll: () {
              // The bar renders from episodesAsync, which can resolve before
              // the independent show provider; skip if the show isn't ready.
              final show = ref.read(ardShowDetailProvider(widget.showId)).value;
              if (show != null) _addAll(show, page.items);
            },
          );
        },
        loading: () => null,
        error: (_, _) => null,
      ),
    );
  }
}

// ── Inline widgets ──────────────────────────────────────────────────────

/// Import progress dialog that watches the provider for live updates.
class _ImportDialogView extends ConsumerWidget {
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(contentImporterProvider);
    final status = state is ImportRunning ? state.status : '';
    final done = state is ImportRunning ? state.done : 0;
    final total = state is ImportRunning ? state.total : 0;

    return PopScope(
      canPop: false,
      child: Dialog(
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.xl),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                status,
                style: const TextStyle(
                  fontFamily: 'Nunito',
                  fontWeight: FontWeight.w700,
                  fontSize: 15,
                ),
              ),
              const SizedBox(height: AppSpacing.md),
              if (total == 0)
                const LinearProgressIndicator(
                  minHeight: 6,
                  backgroundColor: AppColors.surfaceDim,
                  valueColor: AlwaysStoppedAnimation<Color>(AppColors.primary),
                )
              else
                Column(
                  children: [
                    ClipRRect(
                      borderRadius: const BorderRadius.all(AppRadius.pill),
                      child: LinearProgressIndicator(
                        value: done / total,
                        minHeight: 6,
                        backgroundColor: AppColors.surfaceDim,
                        valueColor: const AlwaysStoppedAnimation<Color>(
                          AppColors.primary,
                        ),
                      ),
                    ),
                    const SizedBox(height: AppSpacing.sm),
                    Text(
                      '$done von $total',
                      style: const TextStyle(
                        fontFamily: 'Nunito',
                        fontSize: 13,
                        color: AppColors.textSecondary,
                      ),
                    ),
                  ],
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _TruncationNotice extends StatelessWidget {
  const _TruncationNotice({required this.shown, required this.total});
  final int shown;
  final int total;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(AppSpacing.md),
      child: Text(
        '$shown von $total Folgen angezeigt. '
        'Der Knopf unten fügt auch die übrigen hinzu.',
        style: const TextStyle(
          fontFamily: 'Nunito',
          fontSize: 12,
          color: AppColors.textSecondary,
        ),
        textAlign: TextAlign.center,
      ),
    );
  }
}

class _AddAllBar extends StatelessWidget {
  const _AddAllBar({
    required this.missing,
    required this.isImporting,
    required this.onAddAll,
  });

  /// How many episodes a tap adds, null as long as that's unknown.
  final int? missing;
  final bool isImporting;
  final VoidCallback onAddAll;

  @override
  Widget build(BuildContext context) {
    final label = switch (missing) {
      null => 'Alle Folgen hinzufügen',
      1 => '1 Folge hinzufügen',
      final count => '$count Folgen hinzufügen',
    };

    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.md),
        child: FilledButton.icon(
          key: const Key('add_all_episodes'),
          onPressed: isImporting ? null : onAddAll,
          icon:
              isImporting
                  ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                  : const Icon(Icons.add_rounded),
          label: Text(label, style: const TextStyle(fontFamily: 'Nunito')),
        ),
      ),
    );
  }
}
