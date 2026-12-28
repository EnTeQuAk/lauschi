/// Integration test for the voice that reads titles, on the device's own
/// player.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:lauschi/core/voice/piper_voice.dart';
import 'package:patrol/patrol.dart';

void main() {
  patrolTest('a title cut off at any moment ends quietly', ($) async {
    final voice = await PiperVoice.load();
    addTearDown(voice.dispose);
    const title = 'Pumuckl und das Schlossgespenst';
    await voice.say(title);

    for (var ms = 0; ms < 100; ms += 4) {
      final said = voice.say(title);
      await Future<void>.delayed(Duration(milliseconds: ms));
      await voice.hush();
      await expectLater(said, completes, reason: 'hushed after $ms ms');
    }
  });

  patrolTest('a title ends quietly when the voice goes away', ($) async {
    const title = 'Pumuckl und das Schlossgespenst';
    for (var ms = 0; ms < 100; ms += 20) {
      final voice = await PiperVoice.load();
      final said = voice.say(title);
      await Future<void>.delayed(Duration(milliseconds: ms));
      await voice.dispose();
      await expectLater(said, completes, reason: 'disposed after $ms ms');
    }
  });
}
