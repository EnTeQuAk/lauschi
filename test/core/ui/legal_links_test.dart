import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lauschi/core/ui/connect_consent_note.dart';
import 'package:lauschi/features/parent/screens/tester_note_screen.dart';

void main() {
  const launcher = MethodChannel('plugins.flutter.io/url_launcher');

  for (final (screen, label, url) in [
    (
      const Scaffold(body: ConnectConsentNote()),
      'Nutzungsbedingungen',
      'https://lauschi.app/terms/',
    ),
    (
      const Scaffold(body: ConnectConsentNote()),
      'Datenschutzerklärung',
      'https://lauschi.app/privacy/',
    ),
    (
      const TesterNoteScreen(),
      'Datenschutzerklärung',
      'https://lauschi.app/privacy/',
    ),
  ]) {
    final name = screen is TesterNoteScreen ? 'tester note' : 'connect note';
    testWidgets('a tap on $label in the $name opens $url', (tester) async {
      final opened = <Object?>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(launcher, (
        call,
      ) async {
        if (call.method == 'launch') {
          opened.add((call.arguments as Map<Object?, Object?>)['url']);
        }
        return true;
      });
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          launcher,
          null,
        ),
      );

      await tester.pumpWidget(ProviderScope(child: MaterialApp(home: screen)));
      await tester.tapOnText(find.textRange.ofSubstring(label));
      await tester.pump();

      expect(opened, [url]);
    });
  }
}
