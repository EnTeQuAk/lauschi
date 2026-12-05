import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lauschi/core/database/tile_repository.dart';
import 'package:lauschi/core/theme/app_theme.dart';
import 'package:lauschi/features/parent/screens/parent_dashboard_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('screen readers name the button that leaves parent mode', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [allTilesProvider.overrideWith((_) => Stream.value([]))],
        child: MaterialApp(
          theme: buildAppTheme(),
          home: const ParentDashboardScreen(),
        ),
      ),
    );
    await tester.pump();

    expect(
      tester.getSemantics(find.byKey(const Key('exit_parent_mode'))),
      matchesSemantics(
        tooltip: 'Eltern-Bereich verlassen',
        isButton: true,
        hasTapAction: true,
        hasFocusAction: true,
        hasEnabledState: true,
        isEnabled: true,
        isFocusable: true,
      ),
    );
    semantics.dispose();
  });
}
