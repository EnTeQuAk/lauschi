import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lauschi/core/feature_flags.dart';
import 'package:lauschi/core/log.dart';
import 'package:lauschi/core/telemetry/telemetry.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:shared_preferences/shared_preferences.dart';

part 'debug_settings.g.dart';

const _tag = 'DebugSettings';

const _keyReports = 'debug.reports_enabled';
const _keyReplay = 'debug.replay_enabled';
const _keyMaskText = 'debug.mask_all_text';
const _keyMaskImages = 'debug.mask_all_images';
const _keyNfcEnabled = 'debug.nfc_enabled';

/// User-controlled Sentry diagnostics preferences.
///
/// Stored in SharedPreferences. [reportsEnabled] and [nfcEnabled] apply right
/// away, the other settings when Sentry starts the next time.
class DebugSettings {
  const DebugSettings({
    required this.reportsEnabled,
    required this.replayEnabled,
    required this.maskAllText,
    required this.maskAllImages,
    required this.nfcEnabled,
  });

  /// Load from SharedPreferences. Defaults:
  /// - reportsEnabled: null, so the parent is asked
  /// - replayEnabled: true in debug builds, false in release
  /// - maskAllText: true (privacy-first)
  /// - maskAllImages: true (privacy-first)
  /// - nfcEnabled: false (experimental)
  factory DebugSettings.fromPrefs(SharedPreferences prefs) => DebugSettings(
    reportsEnabled: prefs.getBool(_keyReports),
    replayEnabled: prefs.getBool(_keyReplay) ?? kDebugMode,
    maskAllText: prefs.getBool(_keyMaskText) ?? true,
    maskAllImages: prefs.getBool(_keyMaskImages) ?? true,
    nfcEnabled: prefs.getBool(_keyNfcEnabled) ?? false,
  );

  /// Whether a tester build sends errors and logs to Sentry. Null until the
  /// parent has answered `TesterNoteScreen`, and nothing is sent until then.
  final bool? reportsEnabled;

  /// Whether session replay is captured at all.
  /// Default: true in debug builds, false in release.
  final bool replayEnabled;

  /// Whether all text widgets are replaced with blocks in replay frames.
  final bool maskAllText;

  /// Whether network/asset images are replaced with blocks in replay frames.
  final bool maskAllImages;

  /// Whether NFC tag reading/writing is enabled. Experimental.
  final bool nfcEnabled;

  DebugSettings copyWith({
    bool? reportsEnabled,
    bool? replayEnabled,
    bool? maskAllText,
    bool? maskAllImages,
    bool? nfcEnabled,
  }) => DebugSettings(
    reportsEnabled: reportsEnabled ?? this.reportsEnabled,
    replayEnabled: replayEnabled ?? this.replayEnabled,
    maskAllText: maskAllText ?? this.maskAllText,
    maskAllImages: maskAllImages ?? this.maskAllImages,
    nfcEnabled: nfcEnabled ?? this.nfcEnabled,
  );

  Future<void> saveTo(SharedPreferences prefs) async {
    if (reportsEnabled case final enabled?) {
      await prefs.setBool(_keyReports, enabled);
    }
    await prefs.setBool(_keyReplay, replayEnabled);
    await prefs.setBool(_keyMaskText, maskAllText);
    await prefs.setBool(_keyMaskImages, maskAllImages);
    await prefs.setBool(_keyNfcEnabled, nfcEnabled);
  }
}

/// Whether this build is for testers and can report to Sentry.
final isTesterBuildProvider = Provider<bool>((_) => FeatureFlags.enableSentry);

/// Whether the parent still has to say if this tester build may send reports.
final asksForReportsProvider = Provider<bool>((ref) {
  if (!ref.watch(isTesterBuildProvider)) return false;
  final settings = ref.watch(debugSettingsProvider).value;
  return settings != null && settings.reportsEnabled == null;
});

/// Riverpod notifier for the settings UI. Persists changes immediately.
@Riverpod(keepAlive: true)
class DebugSettingsNotifier extends _$DebugSettingsNotifier {
  @override
  Future<DebugSettings> build() async {
    final prefs = await SharedPreferences.getInstance();
    return DebugSettings.fromPrefs(prefs);
  }

  /// Persist [updated] and update the in-memory state.
  Future<void> save(DebugSettings updated) async {
    final prefs = await SharedPreferences.getInstance();
    await updated.saveTo(prefs);
    state = AsyncData(updated);
    await telemetry.applySettings(updated);
    Log.info(
      _tag,
      'Settings saved',
      data: {
        'reports': updated.reportsEnabled ?? 'unanswered',
        'replay': updated.replayEnabled,
        'maskText': updated.maskAllText,
        'maskImages': updated.maskAllImages,
        'nfc': updated.nfcEnabled,
      },
    );
  }
}
