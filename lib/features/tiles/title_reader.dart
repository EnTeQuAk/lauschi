import 'dart:async' show unawaited;

import 'package:lauschi/core/log.dart';
import 'package:lauschi/core/voice/title_voice.dart';
import 'package:lauschi/features/player/player_provider.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'title_reader.g.dart';

const _tag = 'TitleReader';

/// How long Spotify and Apple Music may take to report that a story plays
/// again.
const _resumeDelay = Duration(seconds: 2);

/// Reads titles aloud for kids who can't read yet. The state is the id
/// of the card whose title is being read, null when it's quiet.
///
/// A story that plays meanwhile pauses, and goes on afterwards.
@riverpod
class TitleReader extends _$TitleReader {
  int _request = 0;

  /// The card whose story waits for the title to end.
  String? _waitingCardId;

  DateTime? _resumedAt;

  /// Whether a story this reader resumed may not be reported as playing yet.
  bool get _isResuming =>
      _resumedAt != null &&
      DateTime.now().difference(_resumedAt!) < _resumeDelay;

  @override
  String? build() {
    // Loads the voice before the first tap and keeps it while a grid with
    // titles is open.
    ref.listen(titleVoiceProvider, (_, _) {});
    // Any story can start meanwhile, from the now-playing bar or an NFC
    // figure for example.
    ref.listen(playerGridStateProvider, (before, now) {
      final plays = now.isPlaying && !(before?.isPlaying ?? false);
      final loads = now.isLoading && !(before?.isLoading ?? false);
      if (loads || (plays && !_isResuming)) {
        unawaited(stop(resumeStory: false));
      }
    });
    final player = ref.read(playerProvider.notifier);
    ref.onDispose(() {
      if (_waitingCardId == null) return;
      // After the disposal, since Riverpod allows no changes to other
      // providers during it.
      unawaited(Future(player.resume));
    });
    return null;
  }

  /// Reads the [title] of a card, or stops when it is being read already.
  Future<void> read(String cardId, String title) async {
    if (state == cardId) {
      await stop();
      return;
    }
    Log.info(_tag, 'Title tapped', data: {'cardId': cardId, 'title': title});
    final request = ++_request;
    state = cardId;
    var said = true;
    try {
      final voice = await ref.read(titleVoiceProvider.future);
      if (!ref.mounted || request != _request) return;
      await _pauseStory();
      if (!ref.mounted || request != _request) return;
      said = await voice.say(title);
    } on Object catch (e, stack) {
      Log.error(_tag, 'Reading failed', exception: e, stackTrace: stack);
    }
    if (!ref.mounted || request != _request) return;
    state = null;
    // Unplugged headphones or a call ended the title. They would have
    // paused the story too.
    if (!said) _waitingCardId = null;
    await _resumeStory();
  }

  /// Goes quiet. A story that waited goes on, unless [resumeStory] is
  /// false because the kid picked another one.
  Future<void> stop({bool resumeStory = true}) async {
    if (state == null) return;
    final request = ++_request;
    state = null;
    if (!resumeStory) _waitingCardId = null;
    await ref.read(titleVoiceProvider).value?.hush();
    // The story keeps waiting when the kid tapped another title meanwhile.
    if (request == _request) await _resumeStory();
  }

  Future<void> _pauseStory() async {
    final player = ref.read(playerProvider);
    if (!player.isPlaying && !_isResuming) return;
    _waitingCardId = player.activeCardId;
    await ref.read(playerProvider.notifier).pause();
  }

  Future<void> _resumeStory() async {
    final waiting = _waitingCardId;
    _waitingCardId = null;
    if (waiting == null || !ref.mounted) return;
    // The kid may have picked another story.
    if (ref.read(playerProvider).activeCardId != waiting) return;
    _resumedAt = DateTime.now();
    await ref.read(playerProvider.notifier).resume();
  }
}
