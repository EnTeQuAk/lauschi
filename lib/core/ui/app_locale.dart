import 'package:flutter/widgets.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

/// lauschi speaks German only, so Flutter's own texts are German too, such
/// as the tooltip of a back button that screen readers announce.
const appSupportedLocales = [Locale('de')];
const appLocalizationsDelegates = GlobalMaterialLocalizations.delegates;
