import 'dart:async' show unawaited;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:lauschi/core/theme/app_theme.dart';
import 'package:url_launcher/url_launcher.dart';

/// Small print for the buttons that connect a streaming provider.
///
/// Spotify wants people to agree to the app's terms and to see its privacy
/// policy, see V.11 and V.12 in https://developer.spotify.com/terms.
class ConnectConsentNote extends StatefulWidget {
  const ConnectConsentNote({super.key});

  @override
  State<ConnectConsentNote> createState() => _ConnectConsentNoteState();
}

class _ConnectConsentNoteState extends State<ConnectConsentNote> {
  final _terms =
      TapGestureRecognizer()..onTap = () => _open('https://lauschi.app/terms/');
  final _privacy =
      TapGestureRecognizer()
        ..onTap = () => _open('https://lauschi.app/privacy/');

  static void _open(String url) => unawaited(
    launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication),
  );

  @override
  void dispose() {
    _terms.dispose();
    _privacy.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    const linkStyle = TextStyle(
      color: AppColors.primary,
      decoration: TextDecoration.underline,
      decorationColor: AppColors.primary,
    );

    return Text.rich(
      TextSpan(
        children: [
          const TextSpan(text: 'Mit dem Verbinden stimmst du den '),
          TextSpan(
            text: 'Nutzungsbedingungen',
            style: linkStyle,
            recognizer: _terms,
          ),
          const TextSpan(text: ' zu. Infos zu deinen Daten findest du in der '),
          TextSpan(
            text: 'Datenschutzerklärung',
            style: linkStyle,
            recognizer: _privacy,
          ),
          const TextSpan(text: '.'),
        ],
      ),
      textAlign: TextAlign.center,
      style: const TextStyle(
        fontFamily: 'Nunito',
        fontSize: 12,
        height: 1.4,
        color: AppColors.textSecondary,
      ),
    );
  }
}
