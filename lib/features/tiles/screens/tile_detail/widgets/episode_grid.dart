import 'dart:async' show unawaited;
import 'dart:math' show pi, sin;

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart' show CustomSemanticsAction;
import 'package:lauschi/core/database/app_database.dart' as db;
import 'package:lauschi/core/log.dart';
import 'package:lauschi/core/providers/provider_type.dart';
import 'package:lauschi/core/router/app_router.dart';
import 'package:lauschi/core/theme/app_theme.dart';
import 'package:lauschi/features/player/player_provider.dart'
    show PlayerGridState;
import 'package:lauschi/features/tiles/card_indicator.dart';
import 'package:lauschi/features/tiles/widgets/audio_tile.dart';
import 'package:lauschi/features/tiles/widgets/title_label.dart';

const _tag = 'EpisodeGrid';

/// Grid of a tile's episodes, with the Weiter card marked.
///
/// It scrolls at two moments only: to the Weiter card when the screen
/// opens, and to it again when the kid comes back from a screen on top
/// (the player) and the Weiter card moved meanwhile. Data changes while
/// the grid is visible never move it.
class EpisodeGrid extends StatefulWidget {
  const EpisodeGrid({
    required this.episodes,
    required this.weiterId,
    required this.player,
    required this.onCardTap,
    required this.onUnavailableTap,
    required this.readWeiter,
    super.key,
    this.showEpisodeTitles = false,
    this.showTitleLabels = false,
    this.latestFirst = false,
    this.onReadTitle,
    this.readingTitle,
  });

  final List<db.TileItem> episodes;

  /// The tile's Weiter card, null when nothing is playable.
  final String? weiterId;

  /// Reads the tile's stored Weiter card, for coming back to the grid
  /// (see `_returnToWeiter`).
  final Future<String?> Function() readWeiter;
  final PlayerGridState player;
  final void Function(db.TileItem card) onCardTap;
  final bool showEpisodeTitles;

  /// Puts the title on a coloured label where [hasTitleLabels] allows it.
  final bool showTitleLabels;

  /// The tile's latest episodes come first (see `Groups.latestFirst`).
  final bool latestFirst;

  /// Reads a labelled episode's title aloud. Null when there is no voice.
  final void Function(String title)? onReadTitle;

  /// The title being read.
  final String? readingTitle;

  /// Called when an unavailable card is tapped. Shows an explanation.
  final VoidCallback onUnavailableTap;

  @override
  State<EpisodeGrid> createState() => _EpisodeGridState();
}

class _EpisodeGridState extends State<EpisodeGrid>
    with SingleTickerProviderStateMixin, RouteAware {
  static const _crossAxisSpacing = 12.0;
  static const _mainAxisSpacing = 16.0;
  static const _gridPadding = EdgeInsets.fromLTRB(
    AppSpacing.screenH,
    AppSpacing.sm,
    AppSpacing.screenH,
    AppSpacing.xxl,
  );

  final _scrollController = ScrollController();
  late final AnimationController _pulseController;

  /// The grid's last layout size, for turning a card index into an offset.
  BoxConstraints? _constraints;

  /// The grid has scrolled to the Weiter card once since it opened.
  bool _openedAtWeiter = false;

  /// The Weiter card when a screen was pushed on top, to pulse the badge
  /// on return when it moved meanwhile.
  String? _weiterWhenCovered;

  ModalRoute<void>? _route;

  @override
  void initState() {
    super.initState();
    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 400),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    if (route != _route) {
      if (_route != null) routeObserver.unsubscribe(this);
      _route = route;
      if (route != null) routeObserver.subscribe(this, route);
    }
  }

  @override
  void dispose() {
    routeObserver.unsubscribe(this);
    _pulseController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  @override
  void didPushNext() => _weiterWhenCovered = widget.weiterId;

  @override
  void didPopNext() => unawaited(_returnToWeiter());

  /// The kid came back from a screen on top. When the Weiter card moved
  /// meanwhile (an episode finished in the player), scroll to it and
  /// pulse the badge, otherwise leave the view where the kid left it.
  ///
  /// Reads the stored Weiter instead of [EpisodeGrid.weiterId]: Riverpod
  /// pauses a covered screen's subscriptions and only resumes them after
  /// the route is back on top, so the widget still carries the old id.
  Future<void> _returnToWeiter() async {
    final covered = _weiterWhenCovered;
    _weiterWhenCovered = null;
    final current = await widget.readWeiter();
    if (!mounted || current == null || current == covered) return;
    _scrollToWeiter(current, animate: true);
    _pulseController.forward(from: 0);
  }

  bool get _hasLabels =>
      widget.showTitleLabels && hasTitleLabels(widget.episodes);

  int _columns(double width) =>
      _hasLabels ? labelledGridColumns(width) : kidGridColumns(width);

  double get _labelHeight => _hasLabels ? TitleLabel.height : 0;

  /// The label colour of the episode at [index]. Counted from the show's
  /// oldest episode, so the others keep theirs when a new one comes out.
  Color _labelColor(int index) {
    final fromOldest =
        widget.latestFirst ? widget.episodes.length - 1 - index : index;
    return labelColors[fromOldest % labelColors.length];
  }

  /// Scroll so the Weiter card sits in the upper third of the viewport.
  /// Runs after the next frame, when the grid has its layout.
  void _scrollToWeiter(String targetId, {required bool animate}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final constraints = _constraints;
      if (!mounted || constraints == null || !_scrollController.hasClients) {
        return;
      }
      final index = widget.episodes.indexWhere((e) => e.id == targetId);
      if (index < 0) return;
      final offset = weiterScrollOffset(
        index: index,
        columns: _columns(constraints.maxWidth),
        width: constraints.maxWidth,
        labelHeight: _labelHeight,
        viewportHeight: constraints.maxHeight,
      ).clamp(0.0, _scrollController.position.maxScrollExtent);
      Log.debug(
        _tag,
        'Scroll to Weiter',
        data: {'itemId': targetId, 'index': '$index', 'animate': '$animate'},
      );
      if (animate) {
        _scrollController.animateTo(
          offset,
          duration: const Duration(milliseconds: 300),
          curve: Curves.easeOutCubic,
        );
      } else {
        _scrollController.jumpTo(offset);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final weiterId = widget.weiterId;
    if (!_openedAtWeiter && weiterId != null) {
      _openedAtWeiter = true;
      _scrollToWeiter(weiterId, animate: false);
    }

    final titles = _hasLabels ? _labelTitles(widget.episodes) : null;

    return LayoutBuilder(
      builder: (context, constraints) {
        _constraints = constraints;
        final columns = _columns(constraints.maxWidth);

        return GridView.builder(
          controller: _scrollController,
          padding: _gridPadding,
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: columns,
            crossAxisSpacing: _crossAxisSpacing,
            mainAxisSpacing: _mainAxisSpacing,
            mainAxisExtent:
                _pictureSize(constraints.maxWidth, columns) + _labelHeight,
          ),
          itemCount: widget.episodes.length,
          itemBuilder: (context, index) {
            final card = widget.episodes[index];
            final indicator = cardIndicator(
              card,
              player: widget.player,
              weiterId: widget.weiterId,
            );
            final title = titles?[index] ?? card.customTitle ?? card.title;
            final read = titles == null ? null : widget.onReadTitle;
            final onRead = read == null ? null : () => read(title);
            Widget tile = AudioTile(
              key: ValueKey(card.id),
              title: title,
              coverUrl: card.coverUrl,
              indicator: indicator,
              kidMode: true,
              episodeNumber: card.episodeNumber,
              showEpisodeTitles: widget.showEpisodeTitles,
              label:
                  titles == null
                      ? null
                      : TitleLabel(
                        title: title,
                        color:
                            indicator.status == CardStatus.unavailable
                                ? AppColors.textSecondary
                                : _labelColor(index),
                        isReading: widget.readingTitle == title,
                        onRead: onRead,
                      ),
              onTap:
                  indicator.status == CardStatus.unavailable
                      ? widget.onUnavailableTap
                      : () => widget.onCardTap(card),
            );
            if (onRead != null) {
              // The label is no element of its own for assistive tech, so
              // each card stays a single stop.
              tile = Semantics(
                customSemanticsActions: {_readAction: onRead},
                child: tile,
              );
            }
            return indicator.isWeiter ? _weiterDecoration(tile) : tile;
          },
        );
      },
    );
  }

  /// Glow, a "Weiter" pill, and the pulse when the badge moved.
  Widget _weiterDecoration(Widget tile) {
    return AnimatedBuilder(
      animation: _pulseController,
      builder: (context, child) {
        final pulseT = sin(_pulseController.value * pi);

        return Transform.scale(
          scale: 1.0 + 0.03 * pulseT,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: const BorderRadius.all(AppRadius.card),
                  boxShadow: [
                    BoxShadow(
                      color: AppColors.primary.withValues(alpha: 0.45),
                      blurRadius: 12,
                      spreadRadius: 1,
                    ),
                  ],
                ),
                child: child,
              ),
              Positioned(
                top: -8,
                left: 0,
                right: 0,
                child: Center(
                  child: ExcludeSemantics(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: AppColors.accent,
                        borderRadius: const BorderRadius.all(AppRadius.pill),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.3),
                            blurRadius: 4,
                            offset: const Offset(0, 2),
                          ),
                        ],
                      ),
                      child: const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.play_arrow_rounded,
                            size: 18,
                            color: AppColors.textOnPrimary,
                          ),
                          SizedBox(width: 2),
                          Text(
                            'Weiter',
                            style: TextStyle(
                              fontFamily: 'Nunito',
                              fontSize: 13,
                              fontWeight: FontWeight.w800,
                              color: AppColors.textOnPrimary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      },
      child: tile,
    );
  }
}

const _readAction = CustomSemanticsAction(label: 'Titel vorlesen');

/// An ARD Sounds show can have labels below its pictures. A tile that mixes
/// providers doesn't, since album covers already name their episode.
bool hasTitleLabels(List<db.TileItem> episodes) =>
    episodes.every((e) => e.provider == ProviderType.ardAudiothek.value);

/// The titles for the labels of [episodes]. ARD Sounds gives the parts of
/// a story one title, so those that repeat name their part.
List<String> _labelTitles(List<db.TileItem> episodes) {
  final titles = [for (final e in episodes) e.customTitle ?? e.title];
  final counts = <String, int>{};
  for (final title in titles) {
    counts[title] = (counts[title] ?? 0) + 1;
  }
  return [
    for (final (i, title) in titles.indexed)
      if (counts[title]! > 1 && episodes[i].partNumber != null)
        '$title, Teil ${episodes[i].partNumber}'
      else
        title,
  ];
}

/// Side of the square picture when [columns] of them share [width].
double _pictureSize(double width, int columns) =>
    (width -
        _EpisodeGridState._gridPadding.horizontal -
        (columns - 1) * _EpisodeGridState._crossAxisSpacing) /
    columns;

/// Scroll offset that puts the card at [index] in the upper third of a
/// [viewportHeight] tall grid, [columns] wide in [width]. A card is a
/// square picture with [labelHeight] below it. Negative for cards near the
/// top, which the caller clamps to 0.
double weiterScrollOffset({
  required int index,
  required int columns,
  required double width,
  required double viewportHeight,
  double labelHeight = 0,
}) {
  final itemHeight = _pictureSize(width, columns) + labelHeight;
  final row = index ~/ columns;
  return _EpisodeGridState._gridPadding.top +
      row * (itemHeight + _EpisodeGridState._mainAxisSpacing) -
      viewportHeight * 0.3;
}
