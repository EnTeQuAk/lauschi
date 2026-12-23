import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lauschi/core/catalog/catalog_service.dart';
import 'package:lauschi/core/catalog/catalog_source.dart';
import 'package:lauschi/core/database/tile_item_repository.dart';
import 'package:lauschi/core/providers/provider_type.dart';
import 'package:lauschi/core/theme/app_theme.dart';
import 'package:lauschi/features/parent/screens/browse_catalog/screen.dart';

class _OfflineStore extends Fake implements CatalogSource {
  @override
  ProviderType get provider => ProviderType.appleMusic;

  @override
  Future<List<CatalogAlbumResult>> searchAlbums(String query) async =>
      throw Exception('offline');
}

void main() {
  for (final (how, clear) in [
    (
      'the X button',
      (WidgetTester tester) => tester.tap(find.byIcon(Icons.close_rounded)),
    ),
    (
      'the keyboard',
      (WidgetTester tester) => tester.enterText(find.byType(TextField), ''),
    ),
  ]) {
    testWidgets('clearing a failed search with $how shows the catalog again', (
      tester,
    ) async {
      // The message stands where the grid of series would be.
      final catalog = find.text('Katalog konnte nicht geladen werden');
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            catalogServiceProvider.overrideWithValue(
              const AsyncError('no catalog', StackTrace.empty),
            ),
            existingItemUrisProvider.overrideWithValue(const {}),
          ],
          child: MaterialApp(
            theme: buildAppTheme(),
            home: BrowseCatalogScreen(catalogSource: _OfflineStore()),
          ),
        ),
      );
      expect(catalog, findsOneWidget);

      await tester.enterText(find.byType(TextField), 'xyznonexistent');
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      expect(find.text('Suche fehlgeschlagen'), findsOneWidget);
      expect(catalog, findsNothing);

      await clear(tester);
      await tester.pump();

      expect(catalog, findsOneWidget);
      expect(find.byIcon(Icons.close_rounded), findsNothing);
    });
  }
}
