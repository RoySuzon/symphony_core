import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:symphony_core/src/core/error/failure.dart';
import 'package:symphony_core/src/features/auth/auth.dart';
import 'package:symphony_core/src/features/networking/domain/auth_token_delegate.dart';
import 'package:symphony_core/src/features/storage/storage.dart';

import '../support/auth_test_support.dart';

void main() {
  setUpAll(registerAuthFallbacks);

  group('SessionTokenDelegate', () {
    late MockAuthRepository repository;
    final refreshed = <AuthSession>[];
    final expired = <Failure>[];

    SessionTokenDelegate createDelegate({bool withExpiryHandler = true}) {
      return SessionTokenDelegate(
        repository: () => repository,
        onSessionRefreshed: refreshed.add,
        onExpired: withExpiryHandler ? expired.add : null,
      );
    }

    setUp(() {
      repository = MockAuthRepository();
      refreshed.clear();
      expired.clear();
      when(() => repository.clearSession()).thenAnswer((_) async {});
    });

    test('returns the access token of the current session', () async {
      when(() => repository.currentSession).thenReturn(testSession());
      final delegate = createDelegate();

      expect(await delegate.getAccessToken(), 'access-1');
    });

    test('returns null when signed out', () async {
      when(() => repository.currentSession).thenReturn(null);

      expect(await createDelegate().getAccessToken(), isNull);
    });

    test(
      'refreshes, notifies the new session and returns the new token',
      () async {
        final renewed = testSession(tokens: testTokens(access: 'access-2'));
        when(
          () => repository.refreshTokens(),
        ).thenAnswer((_) async => renewed.tokens);
        when(() => repository.currentSession).thenReturn(renewed);

        final token = await createDelegate().refreshAccessToken();

        expect(token, 'access-2');
        expect(refreshed, <AuthSession>[renewed]);
      },
    );

    test('returns null when refreshing is impossible', () async {
      when(() => repository.refreshTokens()).thenAnswer((_) async => null);

      expect(await createDelegate().refreshAccessToken(), isNull);
      expect(refreshed, isEmpty);
    });

    test('shares one refresh between concurrent requests', () async {
      final pending = Completer<AuthTokens?>();
      when(() => repository.refreshTokens()).thenAnswer((_) => pending.future);
      when(() => repository.currentSession).thenReturn(testSession());
      final delegate = createDelegate();

      final first = delegate.refreshAccessToken();
      final second = delegate.refreshAccessToken();
      pending.complete(testTokens());

      expect(await first, 'access-1');
      expect(await second, 'access-1');
      verify(() => repository.refreshTokens()).called(1);
      expect(refreshed, hasLength(1));
    });

    test('a failing listener does not break the refresh', () async {
      when(
        () => repository.refreshTokens(),
      ).thenAnswer((_) async => testTokens());
      when(() => repository.currentSession).thenReturn(testSession());
      final delegate = SessionTokenDelegate(
        repository: () => repository,
        onSessionRefreshed: (_) => throw StateError('listener failed'),
      );

      expect(await delegate.refreshAccessToken(), 'access-1');
    });

    test('ends the session through the expiry handler', () async {
      await createDelegate().onSessionExpired();

      expect(expired, hasLength(1));
      expect(expired.single, isA<UnauthorizedFailure>());
      verifyNever(() => repository.clearSession());
    });

    test('does not end a session started after the failed refresh', () async {
      when(() => repository.currentSession).thenReturn(testSession());
      when(() => repository.refreshTokens()).thenAnswer((_) async => null);
      final delegate = createDelegate();

      expect(await delegate.refreshAccessToken(), isNull);
      // The user signed in again before the networking layer gave up.
      when(
        () => repository.currentSession,
      ).thenReturn(testSession(tokens: testTokens(access: 'new-login')));
      await delegate.onSessionExpired();

      expect(expired, isEmpty);
    });

    test('ends the session whose refresh failed', () async {
      when(() => repository.currentSession).thenReturn(testSession());
      when(() => repository.refreshTokens()).thenAnswer((_) async => null);
      final delegate = createDelegate();

      await delegate.refreshAccessToken();
      await delegate.onSessionExpired();

      expect(expired, hasLength(1));
    });

    test('clears the repository session without an expiry handler', () async {
      await createDelegate(withExpiryHandler: false).onSessionExpired();

      verify(() => repository.clearSession()).called(1);
    });
  });

  group('sessionTokenDelegateProvider', () {
    late MockAuthAdapter adapter;

    setUp(() {
      adapter = MockAuthAdapter();
      stubAdapterDefaults(adapter);
      when(() => adapter.login(any())).thenAnswer((_) async => testSession());
    });

    test('is wired to the repository and the controller', () async {
      final storage = InMemoryKeyValueStorage();
      final container = createAuthContainer(adapter: adapter, storage: storage);
      final AuthTokenDelegate delegate = container.read(
        sessionTokenDelegateProvider,
      );
      final controller = container.read(authControllerProvider.notifier);

      expect(await delegate.getAccessToken(), isNull);

      await controller.login(const AuthCredentials(<String, Object?>{}));
      expect(await delegate.getAccessToken(), 'access-1');

      when(() => adapter.refresh(any())).thenAnswer(
        (_) async => testTokens(access: 'access-2', refresh: 'refresh-2'),
      );
      expect(await delegate.refreshAccessToken(), 'access-2');
      expect(
        container.read(authControllerProvider).session?.tokens.accessToken,
        'access-2',
      );

      await delegate.onSessionExpired();
      final state = container.read(authControllerProvider);
      expect(state, isA<AuthUnauthenticated>());
      expect(
        (state as AuthUnauthenticated).failure,
        isA<UnauthorizedFailure>(),
      );
      expect(await readPersistedSession(storage), isNull);
      expect(await delegate.getAccessToken(), isNull);
    });
  });

  group('SessionTokenDelegate.refreshBeforeExpiry', () {
    late MockAuthRepository repository;
    late AuthSession current;
    late DateTime now;
    late int refreshCount;
    late Future<AuthTokens?> Function() onRefresh;

    // Two-hour tokens; the delegate first sees them at testNow.
    final expiry = testNow.add(const Duration(hours: 2));
    final aboutToExpire = expiry.subtract(const Duration(seconds: 30));
    final oldTokens = testTokens(
      access: 'old',
      refresh: null,
      expiresAt: expiry,
    );
    final renewedTokens = testTokens(
      access: 'new',
      refresh: null,
      expiresAt: expiry.add(const Duration(hours: 2)),
    );

    /// A delegate that already saw the current token at [testNow].
    Future<SessionTokenDelegate> createDelegate({
      Duration? refreshBeforeExpiry = const Duration(seconds: 60),
    }) async {
      final delegate = SessionTokenDelegate(
        repository: () => repository,
        refreshBeforeExpiry: refreshBeforeExpiry,
        clock: () => now,
      );
      now = testNow;
      expect(await delegate.getAccessToken(), current.tokens.accessToken);
      now = aboutToExpire;
      return delegate;
    }

    setUp(() {
      repository = MockAuthRepository();
      current = testSession(tokens: oldTokens);
      now = testNow;
      refreshCount = 0;
      onRefresh = () async {
        current = current.copyWith(tokens: renewedTokens);
        return renewedTokens;
      };
      when(() => repository.currentSession).thenAnswer((_) => current);
      when(() => repository.refreshTokens()).thenAnswer((_) {
        refreshCount++;
        return onRefresh();
      });
    });

    test('defaults to one minute', () {
      expect(
        SessionTokenDelegate(repository: () => repository).refreshBeforeExpiry,
        const Duration(seconds: 60),
      );
    });

    test('refreshes a token that expires within the window first', () async {
      final delegate = await createDelegate();

      expect(await delegate.getAccessToken(), 'new');
      expect(refreshCount, 1);
    });

    test('keeps a token that expires later', () async {
      final delegate = await createDelegate();
      now = expiry.subtract(const Duration(minutes: 5));

      expect(await delegate.getAccessToken(), 'old');
      expect(refreshCount, 0);
    });

    test('keeps a token whose expiry is unknown', () async {
      current = testSession(
        tokens: const AuthTokens(accessToken: 'old', refreshToken: 'r'),
      );
      final delegate = await createDelegate();

      expect(await delegate.getAccessToken(), 'old');
      expect(refreshCount, 0);
    });

    test('can be disabled', () async {
      final delegate = await createDelegate(refreshBeforeExpiry: null);

      expect(await delegate.getAccessToken(), 'old');
      expect(refreshCount, 0);
    });

    test('uses at most half of the lifetime of short-lived tokens', () async {
      // 30-second tokens: the window shrinks from 60 s to 15 s.
      current = testSession(
        tokens: testTokens(
          access: 'old',
          refresh: null,
          expiresAt: testNow.add(const Duration(seconds: 30)),
        ),
      );
      final delegate = await createDelegate();

      now = testNow.add(const Duration(seconds: 10));
      expect(await delegate.getAccessToken(), 'old');
      expect(refreshCount, 0);

      now = testNow.add(const Duration(seconds: 16));
      expect(await delegate.getAccessToken(), 'new');
      expect(refreshCount, 1);
    });

    test('returns the current token when the refresh fails', () async {
      onRefresh = () async => null;
      final delegate = await createDelegate();

      expect(await delegate.getAccessToken(), 'old');
      expect(refreshCount, 1);
    });

    test('shares one refresh between concurrent requests', () async {
      final pending = Completer<AuthTokens?>();
      onRefresh = () async {
        final tokens = await pending.future;
        current = current.copyWith(tokens: tokens);
        return tokens;
      };
      final delegate = await createDelegate();

      final first = delegate.getAccessToken();
      final second = delegate.getAccessToken();
      pending.complete(renewedTokens);

      expect(await Future.wait(<Future<String?>>[first, second]), <String?>[
        'new',
        'new',
      ]);
      expect(refreshCount, 1);
    });

    test('requests sent by the refresh itself do not refresh again', () async {
      final delegate = await createDelegate();
      String? tokenSeenByRefresh;
      onRefresh = () async {
        // An adapter whose refresh call goes through the authenticated client.
        tokenSeenByRefresh = await delegate.getAccessToken();
        current = current.copyWith(tokens: renewedTokens);
        return renewedTokens;
      };

      expect(
        await delegate.getAccessToken().timeout(const Duration(seconds: 1)),
        'new',
      );
      expect(tokenSeenByRefresh, 'old');
      expect(refreshCount, 1);
    });
  });
}
