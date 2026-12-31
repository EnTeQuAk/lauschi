import 'dart:async';
import 'dart:convert' show utf8;
import 'dart:io';
import 'dart:isolate';
import 'dart:math' show max;
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha1;
import 'package:flutter/services.dart' show rootBundle;
import 'package:just_audio/just_audio.dart' as ja;
import 'package:lauschi/core/log.dart';
import 'package:lauschi/core/voice/title_voice.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

const _tag = 'PiperVoice';

/// Slower than the voice's own pace, so kids can follow.
const _lengthScale = 1.15;

/// Quiet between two sentences, on top of the 0.2 to 0.4 seconds the voice
/// leaves at their ends.
const _pauseSeconds = 0.3;

/// How much the voice varies its sound and its rhythm. Less than its own 0.667
/// and 0.8, since short titles are easier to understand that way.
const _noiseScale = 0.5;
const _noiseScaleW = 0.333;

/// The loudest moment of a title, where 1 is the maximum. The voice alone is
/// clearly quieter than ARD's stories.
const _peak = 0.9;

const _voice = 'de_DE-thorsten_cc0-medium';
const _model = '$_voice.onnx';
const _tokens = 'tokens.txt';
const _espeakData = 'espeak-ng-data';

/// The files in `assets/voice/`.
const _voiceFiles = [
  _model,
  _tokens,
  '$_espeakData/phontab',
  '$_espeakData/phonindex',
  '$_espeakData/phondata',
  '$_espeakData/intonations',
  '$_espeakData/de_dict',
  '$_espeakData/en_dict',
  '$_espeakData/lang/gmw/de',
  '$_espeakData/lang/gmw/en',
];

/// Piper's German voice Thorsten, spoken on the device, without internet.
class PiperVoice implements Voice {
  PiperVoice._(this._synthesizer, this._voiceDir);

  static Future<PiperVoice> load() async {
    final cache = await getApplicationCacheDirectory();
    // A folder per voice, so an update with another voice doesn't mix with
    // the files and spoken titles of the one before.
    final dir = '${cache.path}/$_voice';
    final voiceDir = Directory('$dir/voice');
    await installVoice(voiceDir);
    return PiperVoice._(
      await SpeechSynthesizer.start(
        voiceDir: voiceDir,
        outputDir: Directory('$dir/spoken'),
      ),
      voiceDir,
    );
  }

  final SpeechSynthesizer _synthesizer;
  final Directory _voiceDir;
  final _player = ja.AudioPlayer();

  /// Counts [say] and [hush] calls, so a text that took a while to
  /// synthesize stays silent when something else came up.
  int _request = 0;
  Future<void> _lastSynthesis = Future.value();

  @override
  Future<bool> say(String text) async {
    final request = ++_request;
    await _player.stop();

    final file = await _synthesize(text, request);
    if (file == null || request != _request) return false;

    try {
      await _player.setFilePath(file);
    } on ja.PlayerInterruptedException {
      // The title was cut off while the player opened its file.
      return false;
    }
    if (request != _request) return false;
    await _playToEnd();
    if (request != _request) return false;
    // The player counts as playing until it is stopped, also at the end.
    // Unplugged headphones and calls pause it.
    final said = _player.playing;
    await _player.stop();
    return said;
  }

  /// `play()` alone never completes when the system refuses the sound, for
  /// example during a call. The player only stops playing then.
  Future<void> _playToEnd() async {
    final paused = _player.playingStream
        .skipWhile((playing) => !playing)
        .firstWhere((playing) => !playing, orElse: () => false);
    await Future.any([paused, _player.play()]);
  }

  @override
  Future<void> hush() {
    _request++;
    return _player.stop();
  }

  @override
  Future<void> dispose() async {
    _request++;
    _synthesizer.dispose();
    await _player.dispose();
  }

  /// The spoken [text] as a file, null when [request] is outdated by the
  /// time the synthesizer is free. A kid who taps five titles in a row
  /// waits for the last one only.
  Future<String?> _synthesize(String text, int request) async {
    final previous = _lastSynthesis;
    final done = Completer<void>();
    _lastSynthesis = done.future;
    try {
      await previous;
      if (request != _request) return null;
      // The engine opens some files for every text, and without them it
      // makes a very short sound and reports no error.
      await installVoice(_voiceDir);
      return await _synthesizer.synthesize(text);
    } finally {
      done.complete();
    }
  }
}

int _copies = 0;

/// Copies the voice out of the app bundle, since the engine reads it from
/// files. The system may clear the cache at any time. An update that changes
/// a file needs another [_voice], since files that exist stay as they are.
Future<void> installVoice(Directory dir) async {
  for (final name in _voiceFiles) {
    final file = File('${dir.path}/$name');
    if (file.existsSync()) continue;
    await file.parent.create(recursive: true);
    final data = await rootBundle.load('assets/voice/$name');
    // Its own name for each copy, since two shows opened quickly copy at
    // the same time.
    final partial = File('${file.path}.${_copies++}.part');
    await partial.writeAsBytes(
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
      // On disk before the rename, or a power cut leaves half a file.
      flush: true,
    );
    await partial.rename(file.path);
  }
}

/// Turns text into sound files in an isolate of its own, since it keeps the
/// processor busy for a moment and the grid has to stay smooth.
class SpeechSynthesizer {
  SpeechSynthesizer._(this._requests);

  /// [libraryPath] is where the engine's native library is, for tests. The
  /// app finds its own.
  static Future<SpeechSynthesizer> start({
    required Directory voiceDir,
    required Directory outputDir,
    String? libraryPath,
  }) async {
    final watch = Stopwatch()..start();
    await outputDir.create(recursive: true);
    final ready = ReceivePort();
    await Isolate.spawn(_run, (
      ready: ready.sendPort,
      voiceDir: voiceDir.path,
      outputDir: outputDir.path,
      libraryPath: libraryPath,
    ), debugName: 'voice');
    final answer = await ready.first;
    if (answer is! SendPort) throw VoiceException('$answer');
    Log.info(_tag, 'Voice ready', data: {'ms': '${watch.elapsedMilliseconds}'});
    return SpeechSynthesizer._(answer);
  }

  final SendPort _requests;

  /// The path of a sound file that says [text].
  Future<String> synthesize(String text) async {
    final watch = Stopwatch()..start();
    final reply = ReceivePort();
    _requests.send((text: text, reply: reply.sendPort));
    final answer = await reply.first as ({String? path, String? error});
    final path = answer.path;
    if (path == null) throw VoiceException(answer.error ?? 'no sound');
    Log.debug(
      _tag,
      'Title spoken',
      data: {'ms': '${watch.elapsedMilliseconds}', 'chars': '${text.length}'},
    );
    return path;
  }

  /// Frees the voice's memory once the current text is done.
  void dispose() => _requests.send(null);
}

class VoiceException implements Exception {
  VoiceException(this.message);

  final String message;

  @override
  String toString() => 'VoiceException: $message';
}

typedef _Start =
    ({SendPort ready, String voiceDir, String outputDir, String? libraryPath});
typedef _Request = ({String text, SendPort reply});

void _run(_Start start) {
  final sherpa.OfflineTts tts;
  try {
    sherpa.initBindings(start.libraryPath);
    tts = sherpa.OfflineTts(
      sherpa.OfflineTtsConfig(
        model: sherpa.OfflineTtsModelConfig(
          vits: sherpa.OfflineTtsVitsModelConfig(
            model: '${start.voiceDir}/$_model',
            tokens: '${start.voiceDir}/$_tokens',
            dataDir: '${start.voiceDir}/$_espeakData',
            noiseScale: _noiseScale,
            noiseScaleW: _noiseScaleW,
            lengthScale: _lengthScale,
          ),
          numThreads: 2,
          debug: false,
        ),
      ),
    );
  } on Object catch (e) {
    start.ready.send('$e');
    return;
  }

  final requests = ReceivePort();
  start.ready.send(requests.sendPort);
  requests.listen((message) {
    if (message == null) {
      tts.free();
      requests.close();
      return;
    }
    final request = message as _Request;
    try {
      final path = _write(tts, request.text, start.outputDir);
      request.reply.send((path: path, error: null));
    } on Object catch (e) {
      request.reply.send((path: null, error: '$e'));
    }
  });
}

/// [title] as the sentences the voice says, with a pause after each. The voice
/// itself hardly stops at a colon.
///
/// Every sentence ends with a full stop, since the voice often swallows the
/// last syllable otherwise and "Riesenotter" sounds like "Riesenot". In
/// "11. April" the lower case makes it say "elfte" instead of "elf" and a
/// pause.
List<String> spokenSentences(String title) => [
  for (final sentence in title
      .trim()
      .replaceAllMapped(_ordinal, (m) => '${m[1]} ${m[2]!.toLowerCase()}')
      .split(_pause))
    if (sentence.contains(_letterOrDigit))
      if (sentence.contains(_sentenceEnd)) sentence else '$sentence.',
];

final _ordinal = RegExp(
  r'\b0?([1-9]\d*\.)\s+(\p{Lu})(?=\p{Ll})',
  unicode: true,
);
final _pause = RegExp(r':\s+|\s+[-–—]\s+|(?<=[!?]|(?<!\d)\.)\s+');
final _letterOrDigit = RegExp(r'[\p{L}\d]', unicode: true);
final _sentenceEnd = RegExp(r'[.!?]$');

/// Keeps every spoken text as a file, so it is there at once next time.
String _write(sherpa.OfflineTts tts, String title, String outputDir) {
  final sentences = spokenSentences(title);
  // Named after what the voice says, so a change to that isn't hidden by a
  // file from before.
  final name = sha1.convert(utf8.encode(sentences.join('\n')));
  final path = '$outputDir/$name.wav';
  if (File(path).existsSync()) return path;

  // The system may have cleared the cache since the start.
  Directory(outputDir).createSync(recursive: true);

  final samples = <double>[];
  for (final sentence in sentences) {
    if (samples.isNotEmpty) {
      samples.addAll(Float32List((_pauseSeconds * tts.sampleRate).round()));
    }
    samples.addAll(tts.generate(text: sentence).samples);
  }
  if (samples.isEmpty) throw VoiceException('no sound for "$title"');
  final peak = samples.fold<double>(0, (peak, s) => max(peak, s.abs()));
  final gain = peak == 0 ? 1.0 : _peak / peak;
  final written = sherpa.writeWave(
    filename: '$path.part',
    samples: Float32List.fromList([for (final s in samples) s * gain]),
    sampleRate: tts.sampleRate,
  );
  if (!written) throw VoiceException('could not write $path');
  File('$path.part').renameSync(path);
  return path;
}
