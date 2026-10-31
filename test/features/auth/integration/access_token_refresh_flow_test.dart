import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:symphony_core/src/core/access/auth_status.dart';
import 'package:symphony_core/src/core/di/core_providers.dart';
import 'package:symphony_core/src/features/auth/auth.dart';
import 'package:symphony_core/src/features/networking/presentation/networking_providers.dart';
import 'package:symphony_core/src/features/storage/storage.dart';

import '../support/auth_test_support.dart';
import 'rest_auth_flow_test.dart'
    show FakeBackend, authorizationOf, jsonResponse;

/// A backend without refresh tokens: every answer is wrapped in a
/// `{success, message, errorCode, data}` envelope, and the refresh endpoint
/// is an authenticated call that only accepts an access token that has not
/// expired yet.
void main() {
  late InMemoryKeyValueStorage storage;
  late Set<String> validAccessTokens;
  late Duration clockShift;
  late int issued;
  late FakeBackend backend;

  Map<String, Object?> envelope(Object? data, {String message = 'Success'}) =>
      <String, Object?>{'success': true, 'message': message, 'data': data};

  Map<String, Object?> failure(String message, String code) =>
      <String, Object?>{
        'success': false,
        'message': message,
        'errorCode': code,
        'data': null,
      };

  Map<String, Object?> tokenPayload(String token, int seconds) =>
      <String, Object?>{
        'accessToken': token,
        'tokenType': 'Bearer',
        'expiresInSeconds': seconds,
        'user': <String, Object?>{
          'userId': 'u-7',
          'userName': 'dr.rahman',
          'fullName': 'Dr. Rahman',
          'roles': <String>['Doctor'],
          'portals': <String>['doctor', 'desk'],
        },
      };

  ResponseBody route(RequestOptions request) {
    final authorization = authorizationOf(request);
    final authorized =
        authorization != null &&
        validAccessTokens.contains(authorization.replaceFirst('Bearer ', ''));
    switch ('${request.method} ${request.uri.path}') {
      case 'POST /staff/auth/login':
        final body = request.data as Map;
        if (body['userName'] != 'dr.rahman' || body['password'] != 'pass') {
          return jsonResponse(
            401,
            failure('Wrong user name or password.', 'INVALID_CREDENTIALS'),
          );
        }
        final token = 'a${++issued}';
        validAccessTokens.add(token);
        return jsonResponse(200, envelope(tokenPayload(token, 7200)));
      case 'POST /staff/auth/refresh':
        if (!authorized) {
          return jsonResponse(
            401,
            failure('The session is not valid.', 'INVALID_CREDENTIALS'),
          );
        }
        final token = 'a${++issued}';
        validAccessTokens.add(token);
        return jsonResponse(200, envelope(tokenPayload(token, 7200)));
      case 'GET /staff/dashboard':
        return authorized
            ? jsonResponse(200, envelope(<String, Object?>{'today': 4}))
            : jsonResponse(401, failure('Expired', 'INVALID_CREDENTIALS'));
    }
    return jsonResponse(404, failure('Not found', 'NOT_FOUND'));
  }

  ProviderContainer createContainer({Duration? refreshBeforeExpiry}) {
    final container = ProviderContainer(
      overrides: [
        symphonyConfigProvider.overrideWithValue(testConfig),
        secureStorageProvider.overrideWithValue(storage),
        httpClientAdapterProvider.overrideWithValue(backend),
        authAdapterProvider.overrideWith(
          (ref) => RestAuthAdapter(
            apiClient: ref.watch(apiClientProvider),
            endpoints: const RestAuthEndpoints(
              login: '/staff/auth/login',
              refresh: '/staff/auth/refresh',
            ),
            refreshWithAccessToken: true,
            loginBody:
                (credentials) => <String, Object?>{
                  'userName': credentials['username'],
                  'password': credentials['password'],
                },
            mapping: const AuthResponseMapping(
              expiresIn: <String>['data.expiresInSeconds'],
              userPermissions: <String>['portals'],
            ),
          ),
        ),
        authTokenDelegateProvider.overrideWith(
          (ref) => SessionTokenDelegate(
            repository: () => ref.read(authRepositoryProvider),
            onSessionRefreshed:
                (session) => ref
                    .read(authControllerProvider.notifier)
                    .updateSession(session),
            onExpired:
                (failure) => ref
                    .read(authControllerProvider.notifier)
                    .handleSessionExpired(failure),
            refreshBeforeExpiry: refreshBeforeExpiry,
            clock: () => DateTime.now().add(clockShift),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  Future<void> signIn(ProviderContainer container) async {
    final result = await container
        .read(authControllerProvider.notifier)
        .login(
          AuthCredentials.usernamePassword(
            username: 'dr.rahman',
            password: 'pass',
          ),
        );
    expect(result.isSuccess, isTrue);
  }

  setUp(() {
    storage = InMemoryKeyValueStorage();
    validAccessTokens = <String>{};
    clockShift = Duration.zero;
    issued = 0;
    backend = FakeBackend(route);
  });

  test('maps the envelope, roles and portals of the sign-in answer', () async {
    final container = createContainer(
      refreshBeforeExpiry: const Duration(seconds: 60),
    );

    await signIn(container);

    final session = container.read(authControllerProvider).session!;
    expect(session.tokens.accessToken, 'a1');
    expect(session.tokens.refreshToken, isNull);
    expect(session.user?.id, 'u-7');
    expect(session.user?.displayName, 'Dr. Rahman');
    final access = container.read(accessContextProvider);
    expect(access.hasRole('Doctor'), isTrue);
    expect(access.hasPermission('doctor'), isTrue);
  });

  test('renews a token that is about to expire before sending the request '
      'and keeps the session', () async {
    final container = createContainer(
      refreshBeforeExpiry: const Duration(seconds: 60),
    );
    await signIn(container);

    final api = container.read(apiClientProvider);
    final first = await api.get<Object?>('/staff/dashboard');
    // 30 seconds before the two-hour token expires.
    clockShift = const Duration(hours: 2) - const Duration(seconds: 30);
    final second = await api.get<Object?>('/staff/dashboard');
    final third = await api.get<Object?>('/staff/dashboard');

    expect(first.statusCode, 200);
    expect(second.statusCode, 200);
    expect(third.statusCode, 200);
    final calls =
        backend.requests
            .map((r) => '${r.uri.path} ${authorizationOf(r)}')
            .toList();
    expect(calls, <String>[
      '/staff/auth/login null',
      '/staff/dashboard Bearer a1',
      '/staff/auth/refresh Bearer a1',
      '/staff/dashboard Bearer a2',
      '/staff/dashboard Bearer a2',
    ]);
    expect(backend.requests[2].data, isNull);
    final state = container.read(authControllerProvider);
    expect(state.status, AuthStatus.authenticated);
    expect(state.session?.tokens.accessToken, 'a2');
    expect((await readPersistedSession(storage))?.tokens.accessToken, 'a2');
  });

  test('without the early refresh an expired token can no longer be '
      'renewed and the session ends', () async {
    final container = createContainer();
    await signIn(container);
    // The token expired on the server before the app noticed.
    validAccessTokens.clear();

    final call = container
        .read(apiClientProvider)
        .get<Object?>('/staff/dashboard');

    await expectLater(call, throwsA(anything));
    expect(
      backend.requests.map((r) => r.uri.path),
      contains('/staff/auth/refresh'),
    );
    expect(
      container.read(authControllerProvider).status,
      AuthStatus.unauthenticated,
    );
  });
}
