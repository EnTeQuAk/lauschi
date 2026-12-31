import 'dart:async';

import 'package:flutter/foundation.dart' show FlutterError;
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
  Completer<bool>? _current;

  /// Holds [hush] back, like a player that takes a moment to stop.
  Future<void> hushed = Future.value();

  bool get isTalking => _current != null && !_current!.isCompleted;

  void finish() => _end(said: true);

  /// The headphones come out, or a call comes in.
  void interrupt() => _end(said: false);

  void _end({required bool said}) {
    if (_current case final c? when !c.isCompleted) c.complete(said);
  }

  @override
  Future<bool> say(String text) {
    said.add(text);
    _end(said: false);
    return (_current = Completer<bool>()).future;
  }

  @override
  Future<void> hush() {
    _end(said: false);
    return hushed;
  }

  @override
  Future<void> dispose() async {}
}

class _FakePlayer extends PlayerNotifier {
  @override
  PlaybackState build() => const PlaybackState();

  void playing(String cardId) =>
      state = PlaybackState(isPlaying: true, activeCardId: cardId);

  void loading(String cardId) =>
      state = PlaybackState(isLoading: true, activeCardId: cardId);

  @override
  Future<void> pause() async => state = state.copyWith(isPlaying: false);

  @override
  Future<void> resume() async => state = state.copyWith(isPlaying: true);
}

/// Reports a pause or resume only when the test calls [report], as Spotify
/// and Apple Music do.
class _SlowPlayer extends _FakePlayer {
  final _reports = <void Function()>[];

  void report() {
    for (final report in _reports) {
      report();
    }
    _reports.clear();
  }

  @override
  Future<void> pause() async => _reports.add(super.pause);

  @override
  Future<void> resume() async => _reports.add(super.resume);
}

void main() {
  late _FakeVoice voice;
  late ProviderContainer container;
  late ProviderSubscription<String?> screen;

  ProviderContainer start(
    Future<Voice> Function() load, {
    _FakePlayer Function() player = _FakePlayer.new,
  }) {
    final container = ProviderContainer(
      overrides: [
        playerProvider.overrideWith(player),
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

  test('a tapped title is logged with its episode', () async {
    final lines = <String>[];
    await runZoned(
      () async {
        final reading = reader().read('a', 'Der Fischotter');
        await pumpEventQueue();
        voice.finish();
        await reading;
      },
      zoneSpecification: ZoneSpecification(
        print: (_, _, _, line) => lines.add(line),
      ),
    );

    expect(
      lines,
      contains(
        allOf(
          contains('Title tapped'),
          contains('cardId: a'),
          contains('title: Der Fischotter'),
        ),
      ),
    );
  });

  /// Reads a title whose card has the title as its id too.
  Future<void> read(String title) => reader().read(title, title);

  _FakePlayer player() =>
      container.read(playerProvider.notifier) as _FakePlayer;
  bool isPlaying() => container.read(playerProvider).isPlaying;
  String? reading() => container.read(titleReaderProvider);

  test('shows which title it reads until the end', () async {
    final done = read('Der Geist');
    expect(reading(), 'Der Geist');
    await pumpEventQueue();
    expect(voice.said, ['Der Geist']);

    voice.finish();
    await done;
    expect(reading(), isNull);
  });

  test('a story pauses for the title and goes on afterwards', () async {
    player().playing('story');

    final done = read('Der Geist');
    await pumpEventQueue();
    expect(isPlaying(), isFalse);

    voice.finish();
    await done;
    expect(isPlaying(), isTrue);
  });

  test('a paused story stays paused', () async {
    player().playing('story');
    await player().pause();

    final done = read('Der Geist');
    await pumpEventQueue();
    voice.finish();
    await done;

    expect(isPlaying(), isFalse);
  });

  test('the next title replaces the first, the story still waits', () async {
    player().playing('story');
    unawaited(read('Der Geist'));
    await pumpEventQueue();

    final second = read('Die Insel');
    await pumpEventQueue();
    expect(voice.said, ['Der Geist', 'Die Insel']);
    expect(reading(), 'Die Insel');
    expect(isPlaying(), isFalse);

    voice.finish();
    await second;
    expect(isPlaying(), isTrue);
  });

  test('another episode with the same title is read too', () async {
    unawaited(reader().read('a', 'Das Buchstabenmonster'));
    await pumpEventQueue();
    unawaited(reader().read('b', 'Das Buchstabenmonster'));
    await pumpEventQueue();

    expect(voice.said, hasLength(2));
    expect(reading(), 'b');
  });

  test('a second tap on the same title stops it', () async {
    player().playing('story');
    unawaited(read('Der Geist'));
    await pumpEventQueue();

    await read('Der Geist');
    await pumpEventQueue();

    expect(voice.said, ['Der Geist']);
    expect(reading(), isNull);
    expect(isPlaying(), isTrue);
  });

  test("picking a story doesn't bring back the one that waited", () async {
    player().playing('story');
    unawaited(read('Der Geist'));
    await pumpEventQueue();

    await reader().stop(resumeStory: false);
    await pumpEventQueue();

    expect(reading(), isNull);
    expect(isPlaying(), isFalse);
  });

  test('goes quiet when the same story starts again elsewhere', () async {
    player().playing('story');
    unawaited(read('Der Geist'));
    await pumpEventQueue();

    await player().resume();
    await pumpEventQueue();

    expect(reading(), isNull);
    expect(voice.isTalking, isFalse);
    expect(isPlaying(), isTrue);
  });

  test('goes quiet when another story loads', () async {
    player().playing('story');
    unawaited(read('Der Geist'));
    await pumpEventQueue();

    player().loading('other');
    await pumpEventQueue();

    expect(reading(), isNull);
    expect(voice.isTalking, isFalse);
    expect(isPlaying(), isFalse);
  });

  test('a story stays paused when something else ends the title', () async {
    player().playing('story');
    final done = read('Der Geist');
    await pumpEventQueue();

    voice.interrupt();
    await done;

    expect(reading(), isNull);
    expect(isPlaying(), isFalse);
  });

  test('a title tapped while the one before stops is read', () async {
    player().playing('story');
    unawaited(read('Der Geist'));
    await pumpEventQueue();
    final stopped = Completer<void>();
    voice.hushed = stopped.future;

    unawaited(read('Der Geist'));
    final second = read('Die Insel');
    await pumpEventQueue();
    stopped.complete();
    await pumpEventQueue();

    expect(reading(), 'Die Insel');
    expect(voice.isTalking, isTrue);
    expect(isPlaying(), isFalse);

    voice.finish();
    await second;
    expect(isPlaying(), isTrue);
  });

  test('a story plays on while the voice still loads', () async {
    final loading = Completer<Voice>();
    container = start(() => loading.future);
    player().playing('story');

    final done = read('Der Geist');
    await pumpEventQueue();
    expect(isPlaying(), isTrue);

    loading.complete(voice);
    await pumpEventQueue();
    expect(isPlaying(), isFalse);
    voice.finish();
    await done;
  });

  group('with a player that reports late,', () {
    late _SlowPlayer slow;

    setUp(() {
      container = start(() async => voice, player: _SlowPlayer.new);
      slow = player() as _SlowPlayer..playing('story');
    });

    test('the next title is read when the story was about to go on', () async {
      final first = read('Der Geist');
      await pumpEventQueue();
      slow.report();
      voice.finish();
      await first;

      final second = read('Die Insel');
      await pumpEventQueue();
      slow.report();
      await pumpEventQueue();
      expect(reading(), 'Die Insel');
      expect(isPlaying(), isFalse);

      voice.finish();
      await second;
      slow.report();
      expect(isPlaying(), isTrue);
    });

    test('the story goes on after two quick taps', () async {
      unawaited(read('Der Geist'));
      await pumpEventQueue();
      await read('Der Geist');
      await pumpEventQueue();
      slow.report();

      expect(reading(), isNull);
      expect(isPlaying(), isTrue);
    });
  });

  test('leaving the show lets the story go on', () async {
    player().playing('story');
    unawaited(read('Der Geist'));
    await pumpEventQueue();

    screen.close();
    await pumpEventQueue();

    expect(isPlaying(), isTrue);
  });

  test('a voice missing from the app leaves the story playing', () async {
    container = start(() async => throw FlutterError('no asset'));
    player().playing('story');

    await read('Der Geist');

    expect(reading(), isNull);
    expect(isPlaying(), isTrue);
  });

  test('a voice that fails to load leaves the story playing', () async {
    container = start(() async => throw VoiceException('kaputt'));
    player().playing('story');

    await read('Der Geist');

    expect(reading(), isNull);
    expect(isPlaying(), isTrue);
    expect(container.read(titleVoiceProvider).hasError, isTrue);
  });
}
