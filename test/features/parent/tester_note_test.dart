import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lauschi/core/app_version.dart';
import 'package:lauschi/core/database/tile_repository.dart';
import 'package:lauschi/core/settings/debug_settings.dart';
import 'package:lauschi/core/theme/app_theme.dart';
import 'package:lauschi/features/parent/screens/parent_dashboard_screen.dart';
import 'package:lauschi/features/parent/screens/settings/screen.dart';
import 'package:lauschi/features/parent/screens/tester_note_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Not `pumpAndSettle`, since the dashboard shows a spinner while the
/// providers load.
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 5; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  Future<void> open(
    WidgetTester tester,
    Widget screen, {
    bool isTesterBuild = true,
  }) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          isTesterBuildProvider.overrideWithValue(isTesterBuild),
          appVersionProvider.overrideWith((ref) => 'test'),
          allTilesProvider.overrideWith((_) => Stream.value([])),
        ],
        child: MaterialApp(theme: buildAppTheme(), home: screen),
      ),
    );
    await _settle(tester);
  }

  for (final (button, answer) in [
    ('tester_note_accept', true),
    ('tester_note_decline', false),
  ]) {
    testWidgets('$button opens the parent area and is remembered', (
      tester,
    ) async {
      await open(tester, const ParentDashboardScreen());
      expect(find.byType(TesterNoteScreen), findsOneWidget);

      await tester.ensureVisible(find.byKey(Key(button)));
      await tester.tap(find.byKey(Key(button)));
      await _settle(tester);

      expect(find.byType(TesterNoteScreen), findsNothing);
      expect(find.byKey(const Key('exit_parent_mode')), findsOneWidget);
      final prefs = await SharedPreferences.getInstance();
      expect(DebugSettings.fromPrefs(prefs).reportsEnabled, answer);
    });
  }

  testWidgets('store builds never show the note', (tester) async {
    await open(tester, const ParentDashboardScreen(), isTesterBuild: false);

    expect(find.byType(TesterNoteScreen), findsNothing);
  });

  testWidgets('the note fits a small phone with large text', (tester) async {
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    await open(tester, const TesterNoteScreen());

    expect(tester.takeException(), isNull);
  });

  testWidgets('the reports switch works without a restart', (tester) async {
    SharedPreferences.setMockInitialValues({'debug.reports_enabled': true});
    tester.view.physicalSize = const Size(1000, 4000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await open(tester, const SettingsScreen());

    SwitchListTile tile(String title) =>
        tester.widget(find.widgetWithText(SwitchListTile, title));
    expect(tile('Berichte an Chris schicken').value, isTrue);
    expect(tile('Session-Aufzeichnungen').onChanged, isNotNull);

    await tester.tap(find.text('Berichte an Chris schicken'));
    await _settle(tester);

    expect(tile('Berichte an Chris schicken').value, isFalse);
    // Recordings are part of the reports.
    expect(tile('Session-Aufzeichnungen').onChanged, isNull);
    expect(find.textContaining('Neustart erforderlich'), findsNothing);
  });
}
