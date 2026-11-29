import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localscribe/services/ble/plaud_credentials.dart';
import 'package:localscribe/services/plaud/plaud_auth.dart';
import 'package:localscribe/services/plaud/plaud_cloud_api.dart';

final _now = DateTime.utc(2026, 11, 29, 12);

PlaudAccount _account({
  String? access = 'AT-old',
  String? refresh = 'RT-old',
  DateTime? expiry,
}) =>
    PlaudAccount(
      userId: 'u1',
      accessToken: access,
      refreshToken: refresh,
      tokenExpiry: expiry,
    );

/// A [PlaudAuth] with no network: `refresh` stands in for the API and `saves`
/// counts persists.
class _Rig {
  _Rig({this.session, this.refreshError});

  final PlaudSession? session;
  final Object? refreshError;
  int refreshCalls = 0;
  int saves = 0;
  String? refreshedWith;

  late final PlaudAuth auth = PlaudAuth(
    now: () => _now,
    save: () async {
      saves++;
    },
    refresh: (a) async {
      refreshCalls++;
      refreshedWith = a.refreshToken;
      if (refreshError != null) throw refreshError!;
      return session!;
    },
  );
}

PlaudSession _newSession({int expiresIn = 86400, String refresh = 'RT-new'}) =>
    PlaudSession(
        accessToken: 'AT-new', refreshToken: refresh, expiresIn: expiresIn);

void main() {
  group('validAccessToken', () {
    test('does not refresh while the token is still valid', () async {
      final rig = _Rig(session: _newSession());
      final a = _account(expiry: _now.add(const Duration(hours: 3)));
      expect(await rig.auth.validAccessToken(a), 'AT-old');
      expect(rig.refreshCalls, 0);
      expect(rig.saves, 0);
    });

    test('refreshes an expired token and saves the result', () async {
      final rig = _Rig(session: _newSession());
      final a = _account(expiry: _now.subtract(const Duration(hours: 1)));
      expect(await rig.auth.validAccessToken(a), 'AT-new');
      expect(rig.refreshedWith, 'RT-old');
      expect(rig.saves, 1);
      expect(a.accessToken, 'AT-new');
      expect(a.refreshToken, 'RT-new');
      expect(a.tokenExpiry, _now.add(const Duration(days: 1)));
    });

    test('refreshes within 5 minutes of expiry', () async {
      final rig = _Rig(session: _newSession());
      final a = _account(expiry: _now.add(const Duration(minutes: 4)));
      expect(await rig.auth.validAccessToken(a), 'AT-new');
      expect(rig.refreshCalls, 1);
    });

    test('refreshes when the expiry is unknown (old account file)', () async {
      final rig = _Rig(session: _newSession());
      final a = _account();
      expect(await rig.auth.validAccessToken(a), 'AT-new');
      expect(rig.refreshCalls, 1);
    });

    test('keeps the old refresh token when none comes back', () async {
      final rig = _Rig(session: _newSession(refresh: ''));
      final a = _account();
      await rig.auth.validAccessToken(a);
      expect(a.refreshToken, 'RT-old');
    });

    test('assumes a short lifetime when the answer has none', () async {
      final rig = _Rig(session: _newSession(expiresIn: 0));
      final a = _account();
      await rig.auth.validAccessToken(a);
      expect(a.tokenExpiry, _now.add(PlaudAuth.unknownLifetime));
      // So the next call does not refresh again.
      await rig.auth.validAccessToken(a);
      expect(rig.refreshCalls, 1);
    });

    test('turns a failed refresh into the friendly exception', () async {
      final rig = _Rig(refreshError: PlaudApiException('refresh failed'));
      final a = _account(expiry: _now.subtract(const Duration(hours: 1)));
      await expectLater(rig.auth.validAccessToken(a),
          throwsA(isA<PlaudSessionExpired>()));
      expect(const PlaudSessionExpired().toString(),
          'Your Plaud sign-in expired, please sign in again.');
    });

    test('an expired token with no refresh token needs a new sign-in',
        () async {
      final rig = _Rig(session: _newSession());
      final a = _account(
          refresh: null, expiry: _now.subtract(const Duration(hours: 1)));
      await expectLater(rig.auth.validAccessToken(a),
          throwsA(isA<PlaudSessionExpired>()));
      expect(rig.refreshCalls, 0);
    });

    test('a network failure keeps a token that may still work', () async {
      final err = DioException(
          requestOptions: RequestOptions(path: '/x'),
          type: DioExceptionType.connectionError);
      final rig = _Rig(refreshError: err);
      final a = _account(expiry: _now.add(const Duration(minutes: 2)));
      expect(await rig.auth.validAccessToken(a), 'AT-old');
    });

    test('parallel callers share one refresh', () async {
      final rig = _Rig(session: _newSession());
      final a = _account();
      final tokens = await Future.wait([
        rig.auth.validAccessToken(a),
        rig.auth.validAccessToken(a),
      ]);
      expect(tokens, ['AT-new', 'AT-new']);
      expect(rig.refreshCalls, 1);
    });
  });

  group('run', () {
    test('refreshes once and retries once after a rejected token', () async {
      final rig = _Rig(session: _newSession());
      final a = _account(expiry: _now.add(const Duration(hours: 3)));
      final used = <String>[];
      final out = await rig.auth.run(a, (t) async {
        used.add(t);
        if (t == 'AT-old') {
          throw PlaudApiException('Plaud file list failed (status 401)',
              status: 401);
        }
        return 'ok';
      });
      expect(out, 'ok');
      expect(used, ['AT-old', 'AT-new']);
      expect(rig.refreshCalls, 1);
    });

    test('treats HTTP 401 as a rejected token', () async {
      final rig = _Rig(session: _newSession());
      final a = _account(expiry: _now.add(const Duration(hours: 3)));
      final out = await rig.auth.run(a, (t) async {
        if (t == 'AT-old') {
          throw DioException(
              requestOptions: RequestOptions(path: '/x'),
              response: Response(
                  requestOptions: RequestOptions(path: '/x'),
                  statusCode: 401));
        }
        return t;
      });
      expect(out, 'AT-new');
    });

    test('gives up with the friendly exception if the retry is rejected too',
        () async {
      final rig = _Rig(session: _newSession());
      final a = _account(expiry: _now.add(const Duration(hours: 3)));
      var calls = 0;
      await expectLater(
          rig.auth.run<String>(a, (t) async {
            calls++;
            throw PlaudApiException('nope', status: 401);
          }),
          throwsA(isA<PlaudSessionExpired>()));
      expect(calls, 2);
      expect(rig.refreshCalls, 1);
    });

    test('a failed refresh after a rejected token is the friendly exception',
        () async {
      final rig = _Rig(refreshError: PlaudApiException('refresh failed'));
      final a = _account(expiry: _now.add(const Duration(hours: 3)));
      await expectLater(
          rig.auth.run<String>(a, (t) async {
            throw PlaudApiException('bad token', status: 401);
          }),
          throwsA(isA<PlaudSessionExpired>()));
    });

    test('other errors pass through without a refresh', () async {
      final rig = _Rig(session: _newSession());
      final a = _account(expiry: _now.add(const Duration(hours: 3)));
      await expectLater(
          rig.auth.run<String>(a, (t) async {
            throw PlaudApiException('boom', status: -5);
          }),
          throwsA(isA<PlaudApiException>()));
      expect(rig.refreshCalls, 0);
    });
  });

  group('isPlaudAuthFailure', () {
    test('recognises auth failures only', () {
      expect(isPlaudAuthFailure(PlaudApiException('x', status: 401)), isTrue);
      expect(isPlaudAuthFailure(PlaudApiException('invalid token')), isTrue);
      expect(isPlaudAuthFailure(PlaudApiException('x', status: -2)), isFalse);
      expect(isPlaudAuthFailure(StateError('x')), isFalse);
    });
  });
}
