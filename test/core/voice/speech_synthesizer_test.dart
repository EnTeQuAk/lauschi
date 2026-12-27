import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lauschi/core/voice/piper_voice.dart';

/// The folder with the engine's library in the pub cache.
String _libraryPath() {
  final config =
      jsonDecode(File('.dart_tool/package_config.json').readAsStringSync())
          as Map<String, dynamic>;
  final package = (config['packages'] as List)
      .cast<Map<String, dynamic>>()
      .firstWhere((p) => p['name'] == 'sherpa_onnx_linux');
  return '${Uri.parse(package['rootUri'] as String).toFilePath()}/linux/x64';
}

/// Runs the real voice from `assets/voice/` (see `tool/fetch_voice.sh`).
void main() {
  group('SpeechSynthesizer', skip: !Platform.isLinux, () {
    late Directory output;

    setUp(() => output = Directory.systemTemp.createTempSync('spoken'));
    tearDown(() => output.deleteSync(recursive: true));

    Future<SpeechSynthesizer> start() => SpeechSynthesizer.start(
      voiceDir: Directory('assets/voice'),
      outputDir: output,
      libraryPath: _libraryPath(),
    );

    /// Length of a mono 16-bit file at the voice's 22,050 samples a second.
    double seconds(String path) => (File(path).lengthSync() - 44) / 2 / 22050;

    test('says a title with a name and a compound word', () async {
      final synthesizer = await start();
      addTearDown(synthesizer.dispose);

      final path = await synthesizer.synthesize(
        'Pumuckl und das Schlossgespenst',
      );

      expect(seconds(path), inInclusiveRange(1, 5));
    });

    test('says a title once and keeps the file', () async {
      final synthesizer = await start();
      addTearDown(synthesizer.dispose);

      final first = await synthesizer.synthesize('Der Geist');
      final written = File(first).lastModifiedSync();
      final second = await synthesizer.synthesize('Der Geist');

      expect(second, first);
      expect(File(second).lastModifiedSync(), written);
      expect(output.listSync(), hasLength(1));
    });
  });
}
