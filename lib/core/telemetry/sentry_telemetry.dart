import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/widgets.dart' as widgets show runApp;
import 'package:flutter/widgets.dart';
import 'package:lauschi/core/feature_flags.dart';
import 'package:lauschi/core/log.dart';
import 'package:lauschi/core/settings/debug_settings.dart';
import 'package:lauschi/core/telemetry/telemetry_backend.dart';
import 'package:sentry_dio/sentry_dio.dart';
import 'package:sentry_flutter/sentry_flutter.dart';

/// The app's telemetry in tester builds.
const TelemetryBackend telemetry = SentryTelemetry();

/// Reports to Sentry when `ENABLE_SENTRY` is set, a `SENTRY_DSN` given and
/// the parent agreed ([DebugSettings.reportsEnabled]).
///
/// Logs and breadcrumbs go to the Sentry SDK either way, which drops them
/// while it isn't initialized.
final class SentryTelemetry implements TelemetryBackend {
  const SentryTelemetry();

  static const _dsn = String.fromEnvironment('SENTRY_DSN');
  static const _isAvailable = FeatureFlags.enableSentry && _dsn != '';

  @override
  Future<void> runApp(Widget app, {required DebugSettings settings}) async {
    if (!_isAvailable) {
      Log.debug('App', 'Starting without Sentry');
      widgets.runApp(app);
      return;
    }

    // SentryWidget is required for session replay. It wraps the app without
    // reports too, since the parent can turn them on while it runs.
    void run() => widgets.runApp(SentryWidget(child: app));
    if (settings.reportsEnabled ?? false) {
      await _start(settings, appRunner: run);
    } else {
      run();
    }
  }

  @override
  Future<void> applySettings(DebugSettings settings) async {
    final enabled = settings.reportsEnabled ?? false;
    if (!_isAvailable || enabled == Sentry.isEnabled) return;
    if (enabled) {
      await _start(settings);
    } else {
      await Sentry.close();
    }
  }

  Future<void> _start(DebugSettings settings, {AppRunner? appRunner}) async {
    const env = String.fromEnvironment(
      'SENTRY_ENVIRONMENT',
      defaultValue: 'development',
    );
    const isDev = env == 'development';

    await SentryFlutter.init((options) {
      options
        ..dsn = _dsn
        ..environment = env
        // TODO(#211): reduce to 0.2 once iOS OAuth is stable
        ..tracesSampleRate = 1.0
        // Structured logs, visible in Sentry Logs tab.
        ..enableLogs = true
        // Session replay, respects user preference; error captures always on.
        ..replay.sessionSampleRate =
            settings.replayEnabled ? (isDev ? 1.0 : 0.0) : 0.0
        ..replay.onErrorSampleRate = settings.replayEnabled ? 1.0 : 0.0
        // Privacy masking lives on options.privacy, not options.replay.
        ..privacy.maskAllText = settings.maskAllText
        ..privacy.maskAllImages = settings.maskAllImages;
    }, appRunner: appRunner);
    Log.info(
      'App',
      'Reports on',
      data: {
        'env': env,
        'replay': settings.replayEnabled,
        'maskText': settings.maskAllText,
        'maskImages': settings.maskAllImages,
      },
    );
  }

  @override
  List<NavigatorObserver> get navigatorObservers => [navigatorObserver()];

  /// Records screen changes without the route arguments: go_router passes
  /// a location's query values to its page as arguments, and an OAuth
  /// callback carries secrets there.
  ///
  /// Navigation transactions still store the arguments, the SDK has no
  /// option for that. Flutter's own deep linking is off (see
  /// AndroidManifest.xml and Info.plist), so the router only ever sees the
  /// app's own locations.
  @visibleForTesting
  static SentryNavigatorObserver navigatorObserver({Hub? hub}) =>
      SentryNavigatorObserver(
        hub: hub,
        routeNameExtractor:
            (settings) =>
                settings == null ? null : RouteSettings(name: settings.name),
      );

  @override
  void instrument(Dio dio) {
    if (FeatureFlags.enableSentry) dio.addSentry();
  }

  @override
  void log(
    LogLevel level,
    String source,
    String message, {
    Map<String, Object>? data,
  }) {
    unawaited(_structuredLog(level, source, message, data));
    unawaited(
      Sentry.addBreadcrumb(
        Breadcrumb(
          category: source,
          message: message,
          level: _breadcrumbLevels[level],
          data: data?.map((k, v) => MapEntry(k, v.toString())),
        ),
      ),
    );
  }

  @override
  void captureException(
    Object exception, {
    required String message,
    StackTrace? stackTrace,
    Map<String, Object>? data,
  }) {
    // Attach the human-readable message and structured data to the event
    // itself, not just the breadcrumb, so the Sentry issue isn't titled by
    // the bare exception.toString() with no context.
    unawaited(
      Sentry.captureException(
        exception,
        stackTrace: stackTrace,
        message: SentryMessage(message),
        withScope: (scope) async {
          if (data != null) {
            await scope.setContexts(
              'log_data',
              data.map((k, v) => MapEntry(k, v.toString())),
            );
          }
        },
      ),
    );
  }

  static const _breadcrumbLevels = {
    LogLevel.debug: SentryLevel.debug,
    LogLevel.info: SentryLevel.info,
    LogLevel.warning: SentryLevel.warning,
    LogLevel.error: SentryLevel.error,
  };

  /// Async wrapper so callers can use [unawaited] without fighting
  /// [FutureOr<void>] directly.
  static Future<void> _structuredLog(
    LogLevel level,
    String source,
    String message,
    Map<String, Object>? data,
  ) async {
    final attrs = {
      if (data != null)
        for (final e in data.entries)
          e.key: SentryAttribute.string(e.value.toString()),
      // Injected last so a caller's data key named 'source' can't clobber
      // the real source tag.
      'source': SentryAttribute.string(source),
    };
    final msg = '[$source] $message';
    final result = switch (level) {
      LogLevel.debug => Sentry.logger.debug(msg, attributes: attrs),
      LogLevel.info => Sentry.logger.info(msg, attributes: attrs),
      LogLevel.warning => Sentry.logger.warn(msg, attributes: attrs),
      LogLevel.error => Sentry.logger.error(msg, attributes: attrs),
    };
    await result;
  }
}
