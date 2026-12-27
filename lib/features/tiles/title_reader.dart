import 'dart:async' show unawaited;

import 'package:lauschi/core/log.dart';
import 'package:lauschi/core/voice/title_voice.dart';
import 'package:lauschi/features/player/player_provider.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'title_reader.g.dart';

const _tag = 'TitleReader';

/// Reads titles aloud for kids who can't read yet. The state is the title
/// being read, null when it's quiet.
///
/// A story that plays meanwhile pauses, and goes on afterwards.
@riverpod
class TitleReader extends _$TitleReader {
  int _request = 0;

  /// The card whose story waits for the title to end.
  String? _waitingCardId;

  @override
  String? build() {
    // Loads the voice before the first tap and keeps it while a grid with
    // titles is open.
    ref.listen(titleVoiceProvider, (_, _) {});
    final player = ref.read(playerProvider.notifier);
    ref.onDispose(() {
      if (_waitingCardId == null) return;
      // After the disposal, since Riverpod allows no changes to other
      // providers during it.
      unawaited(Future(player.resume));
    });
    return null;
  }

  /// Reads [title], or stops when it is being read already.
  Future<void> read(String title) async {
    if (state == title) {
      await stop();
      return;
    }
    final request = ++_request;
    state = title;
    await _pauseStory();
    if (!ref.mounted || request != _request) return;
    try {
      final voice = await ref.read(titleVoiceProvider.future);
      if (request != _request) return;
      await voice.say(title);
    } on Exception catch (e, stack) {
      Log.error(_tag, 'Reading failed', exception: e, stackTrace: stack);
    }
    if (!ref.mounted || request != _request) return;
    state = null;
    await _resumeStory();
  }

  /// Goes quiet. A story that waited goes on, unless [resumeStory] is
  /// false because the kid picked another one.
  Future<void> stop({bool resumeStory = true}) async {
    if (state == null) return;
    _request++;
    state = null;
    if (!resumeStory) _waitingCardId = null;
    await ref.read(titleVoiceProvider).value?.hush();
    await _resumeStory();
  }

  Future<void> _pauseStory() async {
    final player = ref.read(playerProvider);
    if (!player.isPlaying) return;
    _waitingCardId = player.activeCardId;
    await ref.read(playerProvider.notifier).pause();
  }

  Future<void> _resumeStory() async {
    final waiting = _waitingCardId;
    _waitingCardId = null;
    if (waiting == null || !ref.mounted) return;
    // The kid may have started another story, or this one again.
    final player = ref.read(playerProvider);
    if (player.isPlaying || player.activeCardId != waiting) return;
    await ref.read(playerProvider.notifier).resume();
  }
}
