import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lauschi/core/voice/piper_voice.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;

  setUp(() => dir = Directory.systemTemp.createTempSync('voice'));
  tearDown(() => dir.deleteSync(recursive: true));

  Map<String, int> sizes() => {
    for (final file in dir.listSync(recursive: true).whereType<File>())
      file.path: file.lengthSync(),
  };

  test('two shows opened quickly both get the whole voice', () async {
    await Future.wait([installVoice(dir), installVoice(dir)]);

    final installed = sizes();
    expect(installed, isNotEmpty);
    expect(installed.keys.where((path) => path.endsWith('.part')), isEmpty);
    for (final MapEntry(key: path, value: size) in installed.entries) {
      final name = path.substring(dir.path.length);
      expect(size, File('assets/voice$name').lengthSync(), reason: name);
    }
  });

  test('a file the system cleared comes back', () async {
    await installVoice(dir);
    final before = sizes();
    File(before.keys.first).deleteSync();

    await installVoice(dir);

    expect(sizes(), before);
  });
}
