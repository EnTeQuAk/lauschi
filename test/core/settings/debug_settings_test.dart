import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lauschi/core/settings/debug_settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<ProviderContainer> start({required bool isTesterBuild}) async {
    final container = ProviderContainer(
      overrides: [isTesterBuildProvider.overrideWithValue(isTesterBuild)],
    );
    addTearDown(container.dispose);
    await container.read(debugSettingsProvider.future);
    return container;
  }

  for (final (isTesterBuild, stored, asks) in [
    (true, null, isTrue),
    (true, true, isFalse),
    (true, false, isFalse),
    (false, null, isFalse),
  ]) {
    test(
      'tester build $isTesterBuild with the answer $stored asks: $asks',
      () async {
        SharedPreferences.setMockInitialValues({
          if (stored != null) 'debug.reports_enabled': stored,
        });
        final container = await start(isTesterBuild: isTesterBuild);

        expect(container.read(asksForReportsProvider), asks);
      },
    );
  }

  test('another setting leaves the question about reports open', () async {
    SharedPreferences.setMockInitialValues({});
    final container = await start(isTesterBuild: true);

    final settings = await container.read(debugSettingsProvider.future);
    await container
        .read(debugSettingsProvider.notifier)
        .save(settings.copyWith(nfcEnabled: true));

    expect(container.read(asksForReportsProvider), isTrue);
    final prefs = await SharedPreferences.getInstance();
    expect(DebugSettings.fromPrefs(prefs).reportsEnabled, isNull);
  });
}
