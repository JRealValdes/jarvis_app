import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:jarvis_app/agent/remote/auth_service.dart';
import 'package:jarvis_app/agent/remote/endpoint.dart';
import 'package:jarvis_app/data/secure_store.dart';

class _Bases extends RemoteEndpoint {
  _Bases(this.bases);

  final List<String> bases;

  @override
  Future<List<String>> candidateBases() async => bases;
}

void main() {
  group('AuthService refresh', () {
    test('refreshToken stores a new access_token', () async {
      final store = SecureStore.memory();
      await store.setJwtToken('old-jwt');
      final auth = AuthService(
        secureStore: store,
        endpoint: _Bases(['http://jarvis.test:8000']),
        httpClient: MockClient((request) async {
          expect(request.method, 'POST');
          expect(request.url.path, '/token/refresh');
          expect(request.headers['Authorization'], 'Bearer old-jwt');
          return http.Response(
            jsonEncode({
              'access_token': 'new-jwt',
              'token_type': 'bearer',
              'expires_in': null,
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }),
      );

      expect(await auth.refreshToken(), isTrue);
      expect(await store.getJwtToken(), 'new-jwt');
    });

    test('refreshToken returns false on 401', () async {
      final store = SecureStore.memory();
      await store.setJwtToken('dead-jwt');
      final auth = AuthService(
        secureStore: store,
        endpoint: _Bases(['http://jarvis.test:8000']),
        httpClient: MockClient((request) async {
          return http.Response('{"detail":"Invalid token"}', 401);
        }),
      );

      expect(await auth.refreshToken(), isFalse);
      expect(await store.getJwtToken(), 'dead-jwt');
    });

    test('ensureRemoteSession refreshes after invalidAuth', () async {
      final store = SecureStore.memory();
      await store.setJwtToken('expired-jwt');
      var calls = 0;
      final auth = AuthService(
        secureStore: store,
        endpoint: _Bases(['http://jarvis.test:8000']),
        httpClient: MockClient((request) async {
          calls++;
          if (request.url.path == '/validate-token') {
            if (request.headers['Authorization'] == 'Bearer expired-jwt') {
              return http.Response('{"detail":"Token expired"}', 401);
            }
            return http.Response(
              jsonEncode({'status': 'ok'}),
              200,
              headers: {'content-type': 'application/json'},
            );
          }
          if (request.url.path == '/token/refresh') {
            return http.Response(
              jsonEncode({'access_token': 'fresh-jwt', 'token_type': 'bearer'}),
              200,
              headers: {'content-type': 'application/json'},
            );
          }
          fail('Unexpected ${request.method} ${request.url}');
        }),
      );

      final result = await auth.ensureRemoteSession();
      expect(result, TokenValidationResult.valid);
      expect(await store.getJwtToken(), 'fresh-jwt');
      expect(calls, 3); // validate, refresh, validate
    });

    test('ensureRemoteSession keeps invalidAuth when refresh fails', () async {
      final store = SecureStore.memory();
      await store.setJwtToken('bad-jwt');
      final auth = AuthService(
        secureStore: store,
        endpoint: _Bases(['http://jarvis.test:8000']),
        httpClient: MockClient((request) async {
          if (request.url.path == '/validate-token') {
            return http.Response('{"detail":"Invalid token"}', 401);
          }
          return http.Response('{"detail":"Invalid token"}', 401);
        }),
      );

      expect(
        await auth.ensureRemoteSession(),
        TokenValidationResult.invalidAuth,
      );
      expect(await store.getJwtToken(), 'bad-jwt');
    });
  });
}
