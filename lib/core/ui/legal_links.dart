import 'dart:async' show unawaited;

import 'package:flutter/painting.dart';
import 'package:lauschi/core/theme/app_theme.dart';
import 'package:url_launcher/url_launcher.dart';

const legalLinkStyle = TextStyle(
  color: AppColors.primary,
  decoration: TextDecoration.underline,
  decorationColor: AppColors.primary,
);

void openTerms() => _open('https://lauschi.app/terms/');

void openPrivacyPolicy() => _open('https://lauschi.app/privacy/');

void _open(String url) =>
    unawaited(launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication));
