import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lauschi/core/ui/app_locale.dart';

void main() {
  testWidgets('a back button is announced in German', (tester) async {
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        supportedLocales: appSupportedLocales,
        localizationsDelegates: appLocalizationsDelegates,
        home: const SizedBox.shrink(),
      ),
    );
    navigator.currentState!.push(
      MaterialPageRoute<void>(
        builder: (_) => Scaffold(appBar: AppBar(title: const Text('Kacheln'))),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byTooltip('Zurück'), findsOneWidget);
  });
}
