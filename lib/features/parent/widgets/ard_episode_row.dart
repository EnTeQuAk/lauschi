import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lauschi/core/ard/ard_helpers.dart';
import 'package:lauschi/core/ard/ard_image.dart';
import 'package:lauschi/core/ard/ard_models.dart';
import 'package:lauschi/core/database/content_importer.dart';
import 'package:lauschi/core/database/tile_item_repository.dart';
import 'package:lauschi/core/log.dart';
import 'package:lauschi/core/ui/undo_snackbar.dart';
import 'package:lauschi/features/parent/widgets/ard_episode_tile.dart';

const _tag = 'ArdEpisodeRow';

/// An ARD episode that a tap adds to the collection, or removes again.
///
/// The episode goes to the tile with [autoAssignTileId], also when it's in
/// another tile already. Without one it goes to a tile named after its [show].
class ArdEpisodeRow extends ConsumerStatefulWidget {
  const ArdEpisodeRow({
    required this.item,
    required this.show,
    super.key,
    this.autoAssignTileId,
    this.isFeatured = false,
    this.showsShowTitle = false,
    this.onAdded,
  });

  final ArdItem item;
  final ArdProgramSet show;
  final String? autoAssignTileId;
  final bool isFeatured;

  /// Whether to name the show, for lists with episodes of several shows.
  final bool showsShowTitle;

  final VoidCallback? onAdded;

  @override
  ConsumerState<ArdEpisodeRow> createState() => _ArdEpisodeRowState();
}

class _ArdEpisodeRowState extends ConsumerState<ArdEpisodeRow> {
  bool _isBusy = false;

  Future<void> _add() async {
    final ArdEpisodeRow(:item, :show) = widget;
    if (_isBusy || item.bestAudioUrl == null) return;

    Log.info(
      _tag,
      'Adding episode',
      data: {
        'showId': show.id,
        'episodeUri': item.providerUri,
        'title': item.displayTitle,
      },
    );
    setState(() => _isBusy = true);

    try {
      await ref
          .read(contentImporterProvider.notifier)
          .importToGroup(
            groupTitle: show.title,
            groupCoverUrl: ardImageUrl(show.imageUrl),
            cards: [ardPendingCard(item)],
            tileId: widget.autoAssignTileId,
            latestFirst: show.playsLatestFirst,
          );
      if (mounted) widget.onAdded?.call();
    } on Exception catch (e) {
      Log.error(
        _tag,
        'Add episode failed',
        exception: e,
        data: {'episodeUri': item.providerUri},
      );
      showAppSnackBar('Konnte nicht hinzugefügt werden');
    } finally {
      if (mounted) setState(() => _isBusy = false);
    }
  }

  Future<void> _remove() async {
    final item = widget.item;
    if (_isBusy) return;

    Log.info(
      _tag,
      'Removing episode',
      data: {'episodeUri': item.providerUri, 'title': item.displayTitle},
    );
    setState(() => _isBusy = true);

    try {
      final repo = ref.read(tileItemRepositoryProvider);
      final existing = await repo.getByProviderUri(item.providerUri);
      if (existing != null) {
        await repo.delete(existing.id);
        showAppSnackBar('${item.displayTitle} entfernt');
      }
    } on Exception catch (e) {
      Log.error(
        _tag,
        'Remove episode failed',
        exception: e,
        data: {'episodeUri': item.providerUri},
      );
      showAppSnackBar('Konnte nicht entfernt werden');
    } finally {
      if (mounted) setState(() => _isBusy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final tileId = widget.autoAssignTileId;
    final addedUris =
        tileId == null
            ? existingItemUrisProvider
            : itemUrisInTileProvider(tileId);
    final alreadyAdded = ref.watch(
      addedUris.select((uris) => uris.contains(widget.item.providerUri)),
    );
    final cardsLoaded = ref.watch(
      allTileItemsProvider.select((items) => items.hasValue),
    );
    final isImporting = ref.watch(
      contentImporterProvider.select((s) => s.isImporting),
    );

    return ArdEpisodeTile(
      item: widget.item,
      alreadyAdded: alreadyAdded,
      isBusy: _isBusy,
      enabled: cardsLoaded && !isImporting,
      onAdd: _add,
      onRemove: _remove,
      showImageUrl: widget.show.imageUrl,
      showTitle: widget.showsShowTitle ? widget.show.title : null,
      isFeatured: widget.isFeatured,
    );
  }
}
