import 'dart:async';

import '../../../core/error/failure.dart';
import '../../../core/logging/symphony_logger.dart';
import '../../networking/domain/auth_token_delegate.dart';
import '../domain/entities/auth_session.dart';
import '../domain/repositories/auth_repository.dart';

/// [AuthTokenDelegate] backed by the session of an [AuthRepository].
///
/// It lets the `ApiClient` attach the current access token, refresh expired
/// tokens and end the session once the backend keeps rejecting it, without
/// the networking layer knowing anything about authentication.
///
/// Everything is resolved through callbacks, which keeps provider graphs free
/// of cycles and makes the delegate easy to test:
///
/// ```dart
/// SessionTokenDelegate(
///   repository: () => ref.read(authRepositoryProvider),
///   onSessionRefreshed: (session) =>
///       ref.read(authControllerProvider.notifier).updateSession(session),
///   onExpired: (failure) => ref
///       .read(authControllerProvider.notifier)
///       .handleSessionExpired(failure),
/// );
/// ```
class SessionTokenDelegate extends AuthTokenDelegate {
  /// Creates the delegate.
  ///
  /// * [repository] returns the repository holding the session (called on
  ///   every use, never cached).
  /// * [onSessionRefreshed] is told about the session after a successful
  ///   refresh (typically `AuthController.updateSession`).
  /// * [onExpired] ends the session after the backend rejected it (typically
  ///   `AuthController.handleSessionExpired`). Without it the repository's
  ///   session is cleared.
  /// * [refreshBeforeExpiry] renews the tokens before a request when the
  ///   access token expires within this window (only when its expiry is
  ///   known). `null` disables it, so tokens are only refreshed after the
  ///   backend rejects them.
  SessionTokenDelegate({
    required AuthRepository Function() repository,
    void Function(AuthSession session)? onSessionRefreshed,
    FutureOr<void> Function(Failure reason)? onExpired,
    this.refreshBeforeExpiry = const Duration(seconds: 60),
    SymphonyLogger? logger,
    DateTime Function()? clock,
  }) : _repository = repository,
       _onSessionRefreshed = onSessionRefreshed,
       _onExpired = onExpired,
       _logger = logger,
       _clock = clock ?? DateTime.now;

  /// Window before the expiry of the access token in which
  /// [getAccessToken] refreshes it first. `null` disables early refreshes.
  ///
  /// The window never exceeds half of the token's observed lifetime, so
  /// short-lived tokens (shorter than twice the window) are not renewed on
  /// every request.
  ///
  /// Required for backends that renew a session with the access token
  /// itself (it is rejected once expired); it also saves a failed request
  /// on backends with refresh tokens.
  final Duration? refreshBeforeExpiry;

  final DateTime Function() _clock;

  /// The access token seen last and when it was first seen; estimates the
  /// lifetime of tokens.
  String? _observedToken;
  DateTime? _observedAt;

  /// Zone marker of a refresh run by this delegate. Requests sent by the
  /// refresh itself must not start another one.
  static final Object _refreshZoneKey = Object();

  final AuthRepository Function() _repository;
  final void Function(AuthSession session)? _onSessionRefreshed;
  final FutureOr<void> Function(Failure reason)? _onExpired;
  final SymphonyLogger? _logger;

  Future<String?>? _refreshing;

  /// Access token of the session whose last refresh failed.
  String? _failedAccessToken;

  /// Returns the access token of the current session, refreshing it first
  /// when it expires within [refreshBeforeExpiry].
  ///
  /// When that refresh fails the current token is returned; the backend then
  /// decides, and a rejection goes through the regular refresh and expiry
  /// flow.
  @override
  Future<String?> getAccessToken() async {
    final repository = _repository();
    final tokens = repository.currentSession?.tokens;
    if (tokens == null) return null;
    final window = _earlyRefreshWindow(tokens.accessToken, tokens.expiresAt);
    if (window == null ||
        Zone.current[_refreshZoneKey] == true ||
        !tokens.isExpired(leeway: window, now: _clock())) {
      return tokens.accessToken;
    }
    _logger?.debug('Access token about to expire; refreshing it first.');
    final refreshed = await refreshAccessToken();
    return refreshed ?? repository.currentSession?.tokens.accessToken;
  }

  /// [refreshBeforeExpiry], capped at half of the observed lifetime of
  /// [token].
  Duration? _earlyRefreshWindow(String token, DateTime? expiresAt) {
    final window = refreshBeforeExpiry;
    if (window == null || expiresAt == null) return window;
    final now = _clock();
    if (_observedToken != token) {
      _observedToken = token;
      _observedAt = now;
    }
    final half = expiresAt.difference(_observedAt ?? now) ~/ 2;
    if (half.isNegative) return Duration.zero;
    return half < window ? half : window;
  }

  /// Refreshes the tokens through [AuthRepository.refreshTokens] and returns
  /// the new access token, or `null` when refreshing is impossible.
  ///
  /// Concurrent calls share one refresh.
  @override
  Future<String?> refreshAccessToken() {
    return _refreshing ??= runZoned(
      _refresh,
      zoneValues: <Object, Object>{_refreshZoneKey: true},
    ).whenComplete(() {
      _refreshing = null;
    });
  }

  /// Ends the session with an [UnauthorizedFailure] as reason.
  ///
  /// A session started after a failed refresh (the user signed in again in
  /// the meantime) is left untouched.
  @override
  Future<void> onSessionExpired() async {
    final failed = _failedAccessToken;
    _failedAccessToken = null;
    final repository = _repository();
    final current = repository.currentSession;
    if (failed != null &&
        current != null &&
        current.tokens.accessToken != failed) {
      _logger?.debug('Ignoring the expiry of a replaced session.');
      return;
    }
    const reason = UnauthorizedFailure();
    final handler = _onExpired;
    if (handler != null) {
      await handler(reason);
    } else {
      await repository.clearSession();
    }
  }

  Future<String?> _refresh() async {
    final AuthRepository repository;
    try {
      repository = _repository();
    } on Object catch (error, stackTrace) {
      _logger?.error(
        'Unable to resolve the auth repository.',
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    }
    final before = repository.currentSession;
    final tokens = await repository.refreshTokens();
    if (tokens == null) {
      _failedAccessToken = before?.tokens.accessToken;
      return null;
    }
    _failedAccessToken = null;
    final session = repository.currentSession;
    final listener = _onSessionRefreshed;
    if (session != null && listener != null) {
      try {
        listener(session);
      } on Object catch (error, stackTrace) {
        // A failing listener must not break the request being retried.
        _logger?.error(
          'A session listener failed after a token refresh.',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }
    return tokens.accessToken;
  }
}
