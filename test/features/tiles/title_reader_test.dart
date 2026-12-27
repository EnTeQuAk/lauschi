import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lauschi/core/voice/piper_voice.dart';
import 'package:lauschi/core/voice/title_voice.dart';
import 'package:lauschi/features/player/player_provider.dart';
import 'package:lauschi/features/player/player_state.dart';
import 'package:lauschi/features/tiles/title_reader.dart';

/// Says a text until the test calls [finish] or something cuts it off.
class _FakeVoice implements Voice {
  final said = <String>[];
  Completer<void>? _current;

  void finish() => _current?.complete();

  @override
  Future<void> say(String text) {
    said.add(text);
    if (_current case final c? when !c.isCompleted) c.complete();
    return (_current = Completer<void>()).future;
  }

  @override
  Future<void> hush() async {
    if (_current case final c? when !c.isCompleted) c.complete();
  }

  @override
  Future<void> dispose() async {}
}

class _FakePlayer extends PlayerNotifier {
  @override
  PlaybackState build() => const PlaybackState();

  void playing(String cardId) =>
      state = PlaybackState(isPlaying: true, activeCardId: cardId);

  @override
  Future<void> pause() async => state = state.copyWith(isPlaying: false);

  @override
  Future<void> resume() async => state = state.copyWith(isPlaying: true);
}

void main() {
  late _FakeVoice voice;
  late ProviderContainer container;
  late ProviderSubscription<String?> screen;

  ProviderContainer start(Future<Voice> Function() load) {
    final container = ProviderContainer(
      overrides: [
        playerProvider.overrideWith(_FakePlayer.new),
        titleVoiceProvider.overrideWith((_) => load()),
      ],
    );
    addTearDown(container.dispose);
    screen = container.listen(titleReaderProvider, (_, _) {});
    return container;
  }

  setUp(() {
    voice = _FakeVoice();
    container = start(() async => voice);
  });

  TitleReader reader() => container.read(titleReaderProvider.notifier);
  _FakePlayer player() =>
      container.read(playerProvider.notifier) as _FakePlayer;
  bool isPlaying() => container.read(playerProvider).isPlaying;
  String? reading() => container.read(titleReaderProvider);

  test('shows which title it reads until the end', () async {
    final done = reader().read('Der Geist');
    expect(reading(), 'Der Geist');
    await pumpEventQueue();
    expect(voice.said, ['Der Geist']);

    voice.finish();
    await done;
    expect(reading(), isNull);
  });

  test('a story pauses for the title and goes on afterwards', () async {
    player().playing('story');

    final done = reader().read('Der Geist');
    await pumpEventQueue();
    expect(isPlaying(), isFalse);

    voice.finish();
    await done;
    expect(isPlaying(), isTrue);
  });

  test('a paused story stays paused', () async {
    player().playing('story');
    await player().pause();

    final done = reader().read('Der Geist');
    await pumpEventQueue();
    voice.finish();
    await done;

    expect(isPlaying(), isFalse);
  });

  test('the next title replaces the first, the story still waits', () async {
    player().playing('story');
    unawaited(reader().read('Der Geist'));
    await pumpEventQueue();

    final second = reader().read('Die Insel');
    await pumpEventQueue();
    expect(voice.said, ['Der Geist', 'Die Insel']);
    expect(reading(), 'Die Insel');
    expect(isPlaying(), isFalse);

    voice.finish();
    await second;
    expect(isPlaying(), isTrue);
  });

  test('a second tap on the same title stops it', () async {
    player().playing('story');
    unawaited(reader().read('Der Geist'));
    await pumpEventQueue();

    await reader().read('Der Geist');
    await pumpEventQueue();

    expect(voice.said, ['Der Geist']);
    expect(reading(), isNull);
    expect(isPlaying(), isTrue);
  });

  test("picking a story doesn't bring back the one that waited", () async {
    player().playing('story');
    unawaited(reader().read('Der Geist'));
    await pumpEventQueue();

    await reader().stop(resumeStory: false);
    await pumpEventQueue();

    expect(reading(), isNull);
    expect(isPlaying(), isFalse);
  });

  test('leaving the show lets the story go on', () async {
    player().playing('story');
    unawaited(reader().read('Der Geist'));
    await pumpEventQueue();

    screen.close();
    await pumpEventQueue();

    expect(isPlaying(), isTrue);
  });

  test('a voice that fails to load leaves the story playing', () async {
    container = start(() async => throw VoiceException('kaputt'));
    player().playing('story');

    await reader().read('Der Geist');

    expect(reading(), isNull);
    expect(isPlaying(), isTrue);
    expect(container.read(titleVoiceProvider).hasError, isTrue);
  });
}
