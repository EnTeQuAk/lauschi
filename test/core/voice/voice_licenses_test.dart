import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the license page lists eSpeak NG with its source code', () async {
    // The file behind `showLicensePage`. `LicenseRegistry` stays empty in
    // tests, so this reads the file itself.
    final notices = await rootBundle.load('NOTICES.Z');
    final entries = utf8
        .decode(gzip.decode(Uint8List.sublistView(notices)))
        .split('\n${'-' * 80}\n');

    final espeak = entries.singleWhere((e) => e.startsWith('eSpeak NG\n\n'));

    expect(espeak, contains('Jonathan Duddington'));
    expect(espeak, contains('GNU GENERAL PUBLIC LICENSE'));
    expect(espeak, contains('https://github.com/csukuangfj/espeak-ng/tree/'));
  });
}
