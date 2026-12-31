import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:lauschi/core/theme/app_theme.dart';
import 'package:lauschi/core/ui/legal_links.dart';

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
  final _terms = TapGestureRecognizer()..onTap = openTerms;
  final _privacy = TapGestureRecognizer()..onTap = openPrivacyPolicy;

  @override
  void dispose() {
    _terms.dispose();
    _privacy.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Text.rich(
      TextSpan(
        children: [
          const TextSpan(text: 'Mit dem Verbinden stimmst du den '),
          TextSpan(
            text: 'Nutzungsbedingungen',
            style: legalLinkStyle,
            recognizer: _terms,
          ),
          const TextSpan(text: ' zu. Infos zu deinen Daten findest du in der '),
          TextSpan(
            text: 'Datenschutzerklärung',
            style: legalLinkStyle,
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
