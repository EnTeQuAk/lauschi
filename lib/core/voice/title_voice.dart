import 'dart:async' show unawaited;

import 'package:lauschi/core/voice/piper_voice.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'title_voice.g.dart';

/// A voice that says short texts, one at a time.
abstract interface class Voice {
  /// Says [text]. False when something cut it off: [hush], another [say], a
  /// call, or headphones that were unplugged.
  Future<bool> say(String text);

  Future<void> hush();

  Future<void> dispose();
}

/// The voice for titles. It takes memory a small phone needs elsewhere, so
/// it is loaded only while a grid with titles is open, also behind the player.
@Riverpod(retry: _never)
Future<Voice> titleVoice(Ref ref) async {
  final voice = await PiperVoice.load();
  if (ref.mounted) {
    ref.onDispose(() => unawaited(voice.dispose()));
  } else {
    await voice.dispose();
  }
  return voice;
}

Duration? _never(int retryCount, Object error) => null;
