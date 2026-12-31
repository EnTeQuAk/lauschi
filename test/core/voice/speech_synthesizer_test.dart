import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:lauschi/core/voice/piper_voice.dart';

/// The voice writes mono 16-bit WAV files.
const _headerBytes = 44;
const _sampleRate = 22050;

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

/// The longest quiet stretch in a file, in seconds.
double _longestPause(String path) {
  final samples = File(path).readAsBytesSync().buffer.asInt16List(_headerBytes);
  var longest = 0;
  var quiet = 0;
  for (final sample in samples) {
    quiet = sample.abs() < 330 ? quiet + 1 : 0;
    longest = max(longest, quiet);
  }
  return longest / _sampleRate;
}

/// Runs the real voice from `assets/voice/`.
void main() {
  group('spokenSentences', () {
    for (final (title, sentences) in [
      ('Der Geist', ['Der Geist.']),
      (
        'Der Hut des Zauberers: Der Rubin der Morra',
        ['Der Hut des Zauberers.', 'Der Rubin der Morra.'],
      ),
      ('Märchen – Frau Holle', ['Märchen.', 'Frau Holle.']),
      ('Wer da? - Ich', ['Wer da?', 'Ich.']),
      ('Halt! Wer da? Ich.', ['Halt!', 'Wer da?', 'Ich.']),
      ('Luftpiraten - : Kaspar', ['Luftpiraten.', 'Kaspar.']),
      ('Kautzerl-Kinder um 10:30 Uhr', ['Kautzerl-Kinder um 10:30 Uhr.']),
      ('Buchtipp ab 10: Dodo', ['Buchtipp ab 10.', 'Dodo.']),
      ('Zimmer 1-1-0. Der Fluch', ['Zimmer 1-1-0. Der Fluch.']),
      ('Der 11. April', ['Der 11. april.']),
      (
        'Nachrichten vom 02. Oktober 2026',
        ['Nachrichten vom 2. oktober 2026.'],
      ),
      ('Was reimt sich auf … ?', ['Was reimt sich auf … ?']),
      ('Mut ... ?', ['Mut ...']),
    ]) {
      test('of "$title"', () => expect(spokenSentences(title), sentences));
    }
  });

  group('SpeechSynthesizer', skip: !Platform.isLinux, () {
    late Directory output;

    setUp(() => output = Directory.systemTemp.createTempSync('spoken'));
    tearDown(() => output.deleteSync(recursive: true));

    Future<SpeechSynthesizer> start() => SpeechSynthesizer.start(
      voiceDir: Directory('assets/voice'),
      outputDir: output,
      libraryPath: _libraryPath(),
    );

    double seconds(String path) =>
        (File(path).lengthSync() - _headerBytes) / 2 / _sampleRate;

    test('says a title with a name and a compound word', () async {
      final synthesizer = await start();
      addTearDown(synthesizer.dispose);

      final path = await synthesizer.synthesize(
        'Pumuckl und das Schlossgespenst',
      );

      expect(seconds(path), inInclusiveRange(1, 5));
    });

    test('pauses after a colon', () async {
      final synthesizer = await start();
      addTearDown(synthesizer.dispose);

      final path = await synthesizer.synthesize(
        'Der Hut des Zauberers: Der Rubin der Morra',
      );

      expect(_longestPause(path), inInclusiveRange(0.3, 0.9));
    });

    test('says a date without a pause', () async {
      final synthesizer = await start();
      addTearDown(synthesizer.dispose);

      final path = await synthesizer.synthesize('Der 11. April');

      expect(_longestPause(path), lessThan(0.3));
    });

    test('is as loud as it can be without distortion', () async {
      final synthesizer = await start();
      addTearDown(synthesizer.dispose);

      final path = await synthesizer.synthesize('Der Geist');

      final samples = File(
        path,
      ).readAsBytesSync().buffer.asInt16List(_headerBytes);
      final peak = samples.map((s) => s.abs()).reduce(max) / 32768;
      expect(peak, inInclusiveRange(0.85, 0.95));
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
