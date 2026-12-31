import 'dart:async' show unawaited;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lauschi/core/settings/debug_settings.dart';
import 'package:lauschi/core/theme/app_theme.dart';
import 'package:lauschi/core/ui/legal_links.dart';

const _maxTextWidth = 560.0;

const _letter =
    'Vielen Dank, dass ihr lauschi testet!\n\n'
    'Wenn ihr einverstanden seid, schickt mir die Testversion '
    'Fehlermeldungen und Nutzungsdaten, also was ihr antippt, hört und '
    'sucht. Das hilft mir, lauschi besser zu machen. Eure Namen und '
    'E-Mail-Adressen brauche ich nicht, und lauschi schickt sie auch nicht '
    'mit.\n\n'
    'Unter „Über lauschi“ könnt ihr das jederzeit ändern. Mehr dazu steht '
    'in der ';

const _closing = '\n\nViel Spaß!\nChris';

/// Chris's note to the parents who test lauschi. It asks once whether the
/// app may send reports.
///
/// It stands in for the parent dashboard, behind the PIN, so that a parent
/// answers it and not the kid who holds the tablet.
class TesterNoteScreen extends ConsumerStatefulWidget {
  const TesterNoteScreen({super.key});

  @override
  ConsumerState<TesterNoteScreen> createState() => _TesterNoteScreenState();
}

class _TesterNoteScreenState extends ConsumerState<TesterNoteScreen> {
  final _privacy = TapGestureRecognizer()..onTap = openPrivacyPolicy;

  @override
  void dispose() {
    _privacy.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    void answer({required bool reportsEnabled}) {
      final settings = ref.read(debugSettingsProvider).value;
      if (settings == null) return;
      unawaited(
        ref
            .read(debugSettingsProvider.notifier)
            .save(settings.copyWith(reportsEnabled: reportsEnabled)),
      );
    }

    const text = TextStyle(
      fontFamily: 'Nunito',
      fontSize: 16,
      height: 1.5,
      color: AppColors.textPrimary,
    );

    return Scaffold(
      backgroundColor: AppColors.parentBackground,
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(AppSpacing.lg),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: _maxTextWidth),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Image.asset(
                    'assets/images/branding/lauschi-mascot.png',
                    height: 96,
                    excludeFromSemantics: true,
                  ),
                  const SizedBox(height: AppSpacing.md),
                  Text(
                    'Hallihallo!',
                    style: text.copyWith(
                      fontSize: 26,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.md),
                  Text.rich(
                    TextSpan(
                      children: [
                        const TextSpan(text: _letter),
                        TextSpan(
                          text: 'Datenschutzerklärung',
                          style: legalLinkStyle,
                          recognizer: _privacy,
                        ),
                        const TextSpan(text: '.$_closing'),
                      ],
                    ),
                    style: text,
                  ),
                  const SizedBox(height: AppSpacing.lg),
                  FilledButton(
                    key: const Key('tester_note_accept'),
                    onPressed: () => answer(reportsEnabled: true),
                    child: const Text('Einverstanden'),
                  ),
                  const SizedBox(height: AppSpacing.sm),
                  TextButton(
                    key: const Key('tester_note_decline'),
                    onPressed: () => answer(reportsEnabled: false),
                    child: const Text('Lieber nicht'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
