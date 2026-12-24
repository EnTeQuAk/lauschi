import 'dart:async' show unawaited;
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:lauschi/core/apple_music/apple_music_api.dart';
import 'package:lauschi/core/apple_music/apple_music_developer_token.dart';
import 'package:lauschi/core/apple_music/apple_music_stream_resolver.dart';
import 'package:lauschi/core/apple_music/apple_music_web_auth.dart';
import 'package:lauschi/core/log.dart';
import 'package:music_kit/music_kit.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'apple_music_session.g.dart';

const _tag = 'AppleMusicSession';

// ---------------------------------------------------------------------------
// Session state
// ---------------------------------------------------------------------------

/// Apple Music session state. Drives UI (what to show) and player
/// init (whether the Apple Music backend can play content).
///
/// State semantics mirror `SpotifySessionState`:
/// - [AppleMusicLoading]: in-progress (token check, refresh, web auth)
/// - [AppleMusicAuthenticated]: ready to use
/// - [AppleMusicUnauthenticated]: terminal "no credentials, user must
///   re-authenticate". Reached on cold start with no stored token,
///   on token expiry, on user-denied native auth, on logout.
/// - [AppleMusicError]: terminal "something went wrong that isn't the
///   user's fault". Reached when there is no developer token to be had, when
///   the web auth flow returns an unexpected exception, when token
///   decryption fails, etc. UI should treat this like Unauthenticated
///   for the connect prompt, but the message field gives diagnostics.
sealed class AppleMusicState {}

class AppleMusicLoading extends AppleMusicState {}

class AppleMusicUnauthenticated extends AppleMusicState {}

class AppleMusicAuthenticated extends AppleMusicState {
  AppleMusicAuthenticated({
    required this.developerToken,
    required this.musicUserToken,
    required this.storefront,
  });

  final String developerToken;
  final String musicUserToken;
  final String storefront;
}

class AppleMusicError extends AppleMusicState {
  AppleMusicError(this.message);
  final String message;
}

// ---------------------------------------------------------------------------
// AppleMusicSession provider
// ---------------------------------------------------------------------------

/// Central provider for Apple Music auth, streaming, and API.
///
/// Auth strategy differs by platform:
/// - **iOS:** Native MusicKit authorization (system popup). Uses the
///   device-level Apple Music subscription. No tokens to manage.
/// - **Android:** Web OAuth via MusicKit JS. Tokens stored in
///   FlutterSecureStorage, injected into the DRM player.
@Riverpod(keepAlive: true)
class AppleMusicSession extends _$AppleMusicSession {
  /// Platform-backed dependencies default to the real implementations.
  /// The [visibleForTesting] parameters let session tests inject fakes for
  /// the MusicKit SDK, web-auth flow, catalog API, stream resolver and
  /// developer token, plus pin the platform branch. Mirrors the adapter seam on [AppleMusicApi] and
  /// [AppleMusicStreamResolver]. Riverpod constructs this with no arguments.
  AppleMusicSession({
    @visibleForTesting MusicKit? musicKit,
    @visibleForTesting AppleMusicApi? api,
    @visibleForTesting AppleMusicStreamResolver? streamResolver,
    @visibleForTesting AppleMusicWebAuth? webAuth,
    @visibleForTesting AppleMusicDeveloperToken? developerToken,
    @visibleForTesting bool? isIOS,
  }) : _musicKit = musicKit ?? MusicKit(),
       _api = api ?? AppleMusicApi(),
       _streamResolver = streamResolver ?? AppleMusicStreamResolver(),
       _webAuth = webAuth ?? AppleMusicWebAuth(),
       _developerToken = developerToken ?? AppleMusicDeveloperToken(),
       _isIOS = isIOS ?? Platform.isIOS;

  // Native MusicKit SDK: authorization and the developer token on iOS, DRM
  // playback on Android.
  final MusicKit _musicKit;

  final AppleMusicApi _api;
  final AppleMusicStreamResolver _streamResolver;
  final AppleMusicWebAuth _webAuth;

  // Android only: the developer token the lauschi server signs.
  final AppleMusicDeveloperToken _developerToken;
  final bool _isIOS;

  @override
  AppleMusicState build() {
    _streamResolver.onTokenRenewed = _useRenewedToken;
    unawaited(_init());
    return AppleMusicLoading();
  }

  // ── Public accessors ────────────────────────────────────────────────

  MusicKit get musicKit => _musicKit;
  AppleMusicApi get api => _api;
  AppleMusicStreamResolver get streamResolver => _streamResolver;
  AppleMusicWebAuth get webAuth => _webAuth;
  bool get isAuthenticated => state is AppleMusicAuthenticated;

  // ── Init ────────────────────────────────────────────────────────────

  Future<void> _init() async {
    try {
      if (_isIOS) {
        await _initIos();
      } else {
        await _initAndroid();
      }
    } on Exception catch (e) {
      // Anything else (no developer token, native plugin throw,
      // platform channel error) is a real error. Surface the message
      // so callers can show useful diagnostics instead of silently
      // looking like "no credentials".
      Log.error(_tag, 'Init failed', exception: e);
      state = AppleMusicError('Init failed: $e');
    }
  }

  Future<void> _initIos() async {
    // On iOS, check native MusicKit authorization (device-level).
    final authStatus = await _musicKit.authorizationStatus;
    if (authStatus is MusicAuthorizationStatusAuthorized) {
      // MusicKit generates the developer token internally on iOS.
      // We still need it for the catalog API (REST calls).
      final devToken = await _musicKit.requestDeveloperToken();
      final storefront = await _musicKit.currentCountryCode;
      _api.configure(developerToken: devToken, storefront: storefront);
      state = AppleMusicAuthenticated(
        developerToken: devToken,
        musicUserToken:
            '', // Not used on iOS; MusicKit handles auth internally.
        storefront: storefront,
      );
      Log.info(
        _tag,
        'iOS: MusicKit authorized',
        data: {'storefront': storefront},
      );
    } else {
      state = AppleMusicUnauthenticated();
      Log.info(_tag, 'iOS: MusicKit not authorized');
    }
  }

  Future<void> _initAndroid() async {
    final webTokens = await _webAuth.loadStored();
    if (webTokens != null) {
      final devToken = await _developerToken.current();
      _configure(devToken, webTokens.musicUserToken, webTokens.storefront);
      // Pass token to native side to trigger TLS pre-warming.
      unawaited(_musicKit.setMusicUserToken(webTokens.musicUserToken));
      state = AppleMusicAuthenticated(
        developerToken: devToken,
        musicUserToken: webTokens.musicUserToken,
        storefront: webTokens.storefront,
      );
      Log.info(
        _tag,
        'Restored from stored web token',
        data: {'storefront': webTokens.storefront},
      );
      return;
    }

    state = AppleMusicUnauthenticated();
    Log.info(_tag, 'No stored token, needs web auth');
  }

  // ── Auth flow ───────────────────────────────────────────────────────

  Future<void> connect() async {
    state = AppleMusicLoading();
    try {
      if (_isIOS) {
        // Native MusicKit auth: system popup.
        final authStatus = await _musicKit.requestAuthorizationStatus();
        if (authStatus is MusicAuthorizationStatusAuthorized) {
          final devToken = await _musicKit.requestDeveloperToken();
          final storefront = await _musicKit.currentCountryCode.catchError(
            (_) => 'de',
          );
          _api.configure(developerToken: devToken, storefront: storefront);
          state = AppleMusicAuthenticated(
            developerToken: devToken,
            musicUserToken: '',
            storefront: storefront,
          );
          Log.info(_tag, 'Connected via native MusicKit auth');
        } else {
          // User denied the system popup. Not an error — the user
          // chose this. Stay Unauthenticated and let them retry later.
          state = AppleMusicUnauthenticated();
          Log.warn(_tag, 'Native auth denied');
        }
      } else {
        // Android: web auth flow. The deep-link handleCallback drives the
        // token exchange, configure, and setAuthenticated. It has to,
        // since on an app-kill relaunch it runs with no connect() awaiting.
        // connect() only supplies the dev token for the auth page and
        // awaits completion; repeating that work here double-configured and
        // could flip an already-authenticated session to Error.
        final devToken = await _developerToken.current();
        await _webAuth.login(developerToken: devToken);
        Log.info(_tag, 'Web auth flow completed');
      }
    } on Exception catch (e) {
      // The auth flow itself threw — e.g., the web auth WebView
      // crashed, the developer token fetch failed, the network dropped during
      // the OAuth round-trip. This is an error, not "user has no
      // credentials" (Spotify uses the same distinction).
      Log.error(_tag, 'Auth failed', exception: e);
      state = AppleMusicError('Connect failed: $e');
    }
  }

  Future<bool> handleCallback(Uri uri) async {
    try {
      final tokens = await _webAuth.handleCallback(uri);
      if (tokens != null) {
        final devToken = await _developerToken.current();
        _configure(devToken, tokens.musicUserToken, tokens.storefront);
        state = AppleMusicAuthenticated(
          developerToken: devToken,
          musicUserToken: tokens.musicUserToken,
          storefront: tokens.storefront,
        );
        Log.info(_tag, 'Authenticated via callback');
        return true;
      }
      return false;
    } on Exception catch (e, stack) {
      Log.error(_tag, 'Callback failed', exception: e, stackTrace: stack);
      state = AppleMusicError('OAuth callback failed: $e');
      return false;
    }
  }

  Future<void> disconnect() async {
    if (!_isIOS) {
      await _webAuth.logout();
    }
    // On iOS, native MusicKit auth can't be revoked from within the app.
    // The user manages this in Settings → Privacy → Media & Apple Music.
    state = AppleMusicUnauthenticated();
    Log.info(_tag, 'Disconnected');
  }

  /// Handle a token rejected mid-use (expired or revoked). Apple only
  /// surfaces this during playback (resolveStream), so the player wires
  /// the backend's onAuthExpired here. Drops the stale credentials and
  /// returns to Unauthenticated so the UI prompts re-auth, the transition
  /// the init path used to imply but could never actually reach.
  Future<void> handleExpiredToken() async {
    if (state is AppleMusicUnauthenticated) return;
    Log.info(_tag, 'Token expired during use, needs re-auth');
    if (!_isIOS) {
      await _webAuth.logout();
    }
    state = AppleMusicUnauthenticated();
  }

  // ── Internal ────────────────────────────────────────────────────────

  void _configure(String devToken, String musicUserToken, String storefront) {
    _api.configure(developerToken: devToken, storefront: storefront);
    _streamResolver.configure(
      developerToken: devToken,
      musicUserToken: musicUserToken,
    );
  }

  void _useRenewedToken(String token) {
    final auth = state;
    if (auth is! AppleMusicAuthenticated) return;
    state = AppleMusicAuthenticated(
      developerToken: auth.developerToken,
      musicUserToken: token,
      storefront: auth.storefront,
    );
    unawaited(_webAuth.storeRenewedToken(token));
  }

  /// Re-warm TLS connections to Apple's servers. Called on app resume
  /// from background (screen on after idle, app foregrounded after switch).
  /// Connections may have been evicted during idle/Doze.
  void prewarmConnections() {
    // TLS pre-warm is Android-only (Fairphone 6 TLS handshake issue).
    // iOS uses Network.framework which handles TLS session resumption
    // automatically. With native MusicKit, no direct HTTP calls are made.
    if (_isIOS) return;
    if (state is! AppleMusicAuthenticated) return;
    final auth = state as AppleMusicAuthenticated;
    unawaited(_musicKit.setMusicUserToken(auth.musicUserToken));
    unawaited(refreshDeveloperToken());
  }

  /// Picks up a new developer token on Android. A kids tablet can run for
  /// months without a restart, longer than a token lasts, so app resume
  /// checks it, and the next playback starts with the new one. A failed
  /// fetch keeps the current token, which still has days to go.
  @visibleForTesting
  Future<void> refreshDeveloperToken() async {
    final auth = state;
    if (_isIOS || auth is! AppleMusicAuthenticated) return;
    try {
      final devToken = await _developerToken.current();
      if (devToken == auth.developerToken || !identical(state, auth)) return;
      _configure(devToken, auth.musicUserToken, auth.storefront);
      state = AppleMusicAuthenticated(
        developerToken: devToken,
        musicUserToken: auth.musicUserToken,
        storefront: auth.storefront,
      );
      Log.info(_tag, 'Developer token refreshed');
    } on Exception catch (e) {
      Log.warn(_tag, 'Developer token refresh failed', data: {'error': '$e'});
    }
  }
}
