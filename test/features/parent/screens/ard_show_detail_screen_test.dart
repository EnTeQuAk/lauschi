import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lauschi/core/ard/ard_api.dart';
import 'package:lauschi/core/ard/ard_models.dart';
import 'package:lauschi/core/database/tile_item_repository.dart';
import 'package:lauschi/core/theme/app_theme.dart';
import 'package:lauschi/features/parent/screens/ard_show_detail/screen.dart';

const _offline = ArdApiException('offline', isNetworkError: true);

class _OfflineArdApi extends ArdApi {
  _OfflineArdApi({required this.hasShow});

  /// Whether the show still loaded before the connection was gone.
  final bool hasShow;

  @override
  Future<ArdProgramSet?> getProgramSet(String id) async =>
      hasShow ? ArdProgramSet(id: id, title: 'Ohrenbär') : throw _offline;

  @override
  Future<ArdItemPage> getItems({
    required String programSetId,
    int first = 50,
    String? after,
    bool publishedOnly = true,
  }) async => throw _offline;
}

void main() {
  for (final (hasShow, message) in [
    (false, 'Sendung konnte nicht geladen werden'),
    (true, 'Folgen konnten nicht geladen werden'),
  ]) {
    testWidgets('offline it says at once: $message', (tester) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            ardApiProvider.overrideWithValue(_OfflineArdApi(hasShow: hasShow)),
            existingItemUrisProvider.overrideWithValue(const {}),
          ],
          child: MaterialApp(
            theme: buildAppTheme(),
            home: const ArdShowDetailScreen(showId: '1'),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(find.text(message), findsOneWidget);

      // Riverpod keeps trying with a timer, which stops with the screen.
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 10));
    });
  }
}
