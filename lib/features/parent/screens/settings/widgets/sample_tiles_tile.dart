import 'dart:async' show unawaited;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lauschi/core/ard/ard_api.dart';
import 'package:lauschi/core/catalog/catalog_service.dart';
import 'package:lauschi/core/database/content_importer.dart';
import 'package:lauschi/core/database/tile_repository.dart';
import 'package:lauschi/core/log.dart';
import 'package:lauschi/core/theme/app_theme.dart';
import 'package:lauschi/features/parent/sample_tiles.dart';
import 'package:lauschi/features/parent/screens/browse_catalog/widgets/catalog_helpers.dart';
import 'package:lauschi/features/parent/widgets/import_progress_dialog.dart';

const _tag = 'SampleTilesTile';

/// Tester action that fills an empty app with the store screenshot tiles,
/// see [loadSampleTiles].
class SampleTilesTile extends ConsumerStatefulWidget {
  const SampleTilesTile({super.key});

  @override
  ConsumerState<SampleTilesTile> createState() => _SampleTilesTileState();
}

class _SampleTilesTileState extends ConsumerState<SampleTilesTile> {
  bool _loading = false;

  void _show(String message) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _load() async {
    final source = resolveSourceWidget(ref, sampleTilesProvider.value);
    if (source == null) {
      _show('Verbinde zuerst ${sampleTilesProvider.displayName}.');
      return;
    }
    final tiles = ref.read(tileRepositoryProvider);
    if ((await tiles.getAllFlat()).isNotEmpty) {
      if (mounted) _show('Geht nur, solange es noch keine Kacheln gibt.');
      return;
    }
    if (!mounted) return;

    setState(() => _loading = true);
    final status = ValueNotifier<String>('Lade Katalog…');
    final progress = ValueNotifier<(int, int)>((0, 0));
    unawaited(
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder:
            (_) => ImportProgressDialog(status: status, progress: progress),
      ),
    );

    String message;
    try {
      await loadSampleTiles(
        catalog: await ref.read(catalogServiceProvider.future),
        source: source,
        ard: ref.read(ardApiProvider),
        importer: ref.read(contentImporterProvider.notifier),
        tiles: tiles,
        onStatus: (text) => status.value = text,
      );
      message = 'Beispiel-Kacheln geladen';
      // Catch-all, not `on Exception`: the loader throws StateError (an
      // Error), and the dialog has to close either way.
      // ignore: avoid_catches_without_on_clauses
    } catch (e) {
      Log.error(_tag, 'Loading sample tiles failed', exception: e);
      message = 'Laden fehlgeschlagen: $e';
    }

    if (!mounted) return;
    Navigator.of(context).pop();
    _show(message);
    setState(() => _loading = false);
    status.dispose();
    progress.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListTile(
      key: const Key('load_sample_tiles'),
      tileColor: AppColors.parentSurface,
      leading: const Icon(
        Icons.photo_library_outlined,
        color: AppColors.textSecondary,
      ),
      title: const Text(
        'Beispiel-Kacheln laden',
        style: TextStyle(
          fontFamily: 'Nunito',
          fontWeight: FontWeight.w600,
          fontSize: 15,
        ),
      ),
      subtitle: Text(
        'Die Kacheln der Store-Screenshots, für eine leere App. '
        'Braucht ${sampleTilesProvider.displayName}.',
        style: const TextStyle(
          fontFamily: 'Nunito',
          fontSize: 12,
          color: AppColors.textSecondary,
        ),
      ),
      enabled: !_loading,
      onTap: _load,
    );
  }
}
