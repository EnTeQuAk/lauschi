import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lauschi/core/ui/connect_consent_note.dart';

void main() {
  const launcher = MethodChannel('plugins.flutter.io/url_launcher');

  for (final (label, url) in [
    ('Nutzungsbedingungen', 'https://lauschi.app/terms/'),
    ('Datenschutzerklärung', 'https://lauschi.app/privacy/'),
  ]) {
    testWidgets('a tap on $label opens $url', (tester) async {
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

      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: ConnectConsentNote())),
      );
      await tester.tapOnText(find.textRange.ofSubstring(label));
      await tester.pump();

      expect(opened, [url]);
    });
  }
}
