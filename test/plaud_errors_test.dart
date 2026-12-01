import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localscribe/services/ble/plaud_device.dart';
import 'package:localscribe/services/plaud/plaud_auth.dart';
import 'package:localscribe/services/plaud/plaud_cloud_api.dart';
import 'package:localscribe/ui/plaud_errors.dart';

DioException _dio({int? status, DioExceptionType? type}) {
  final ro = RequestOptions(path: '/x');
  return DioException(
    requestOptions: ro,
    type: type ??
        (status == null
            ? DioExceptionType.connectionError
            : DioExceptionType.badResponse),
    response: status == null
        ? null
        : Response<dynamic>(requestOptions: ro, statusCode: status),
  );
}

void main() {
  group('describePlaudError', () {
    test('network failures say Plaud could not be reached', () {
      const want = "Couldn't reach Plaud. Check your connection.";
      expect(describePlaudError(_dio()), want);
      expect(describePlaudError(const SocketException('no route')), want);
      expect(
          describePlaudError(_dio(type: DioExceptionType.connectionTimeout)),
          want);
    });

    test('HTTP 429 and rate-limit messages are "Too many attempts"', () {
      const want = 'Too many attempts. Try again later.';
      expect(describePlaudError(_dio(status: 429)), want);
      expect(
          describePlaudError(PlaudApiException(
              'Plaud MFA verify-code failed (status 429): too many requests',
              status: 429)),
          want);
      expect(
          describePlaudError(PlaudApiException(
              'Plaud MFA send-code failed (status -1): rate limit exceeded')),
          want);
    });

    test('server errors and unknown HTTP answers have no status numbers', () {
      expect(describePlaudError(_dio(status: 503)),
          'Plaud is having trouble right now. Try again later.');
      expect(describePlaudError(_dio(status: 404)),
          "Plaud didn't accept the request. Try again later.");
      expect(describePlaudError(_dio(status: 401)), PlaudSessionExpired.message);
    });

    test('Plaud API statuses map to plain sentences', () {
      expect(
          describePlaudError(PlaudApiException(
              'Plaud login failed (status -2): wrong account or password',
              status: -2)),
          "That email or password isn't right.");
      expect(
          describePlaudError(PlaudApiException(
              'Plaud MFA verify-code failed (status -2100): code expired, '
              'please resend',
              status: -2100)),
          'Code expired. Request a new one.');
      expect(
          describePlaudError(PlaudApiException(
              'Plaud file list failed (status 401): unauthorized',
              status: 401)),
          PlaudSessionExpired.message);
      expect(
          describePlaudError(PlaudApiException(
              'Plaud file list failed (status -7): quota full',
              status: -7)),
          'Plaud said: quota full.');
      expect(describePlaudError(PlaudApiException('Plaud device list: oops')),
          "Plaud couldn't complete that. Try again later.");
    });

    test('an expired sign-in is shown as is', () {
      expect(describePlaudError(const PlaudSessionExpired()),
          PlaudSessionExpired.message);
    });

    test('a cancelled sync is not an error message', () {
      expect(describePlaudError(const PlaudSyncCancelled()), 'Cancelled.');
    });

    test('recorder not found asks to keep it close', () {
      expect(
          describePlaudError(TimeoutException(
              'recorder not found (is it on and not in the Plaud app?)')),
          "Couldn't find the recorder. Keep the recorder close to your phone "
          'and try again. Not working? Close the Plaud app, it may be '
          'connected to your recorder.');
      expect(
          describePlaudError(TimeoutException(
              'recorder 8888 not found; nearby recorder 7777 is not on this '
              'account')),
          "Couldn't find that recorder. The one nearby isn't on this Plaud "
          'account.');
    });

    test('BLE connect, handshake and reply failures', () {
      expect(describePlaudError(TimeoutException('connect timeout')),
          "Couldn't connect to the recorder. Keep the recorder close to your "
          'phone and try again. Not working? Close the Plaud app, it may be '
          'connected to your recorder.');
      expect(describePlaudError(TimeoutException('no reply to op 0x1a')),
          "The recorder didn't answer. Keep the recorder close to your phone "
          'and try again.');
      expect(
          describePlaudError(TimeoutException(
              'no wrapped-key response (key not enrolled?)')),
          allOf(startsWith("Couldn't set up a secure link"),
              contains('stop the recording on the recorder first.')));
      expect(
          describePlaudError(Exception(
              'GenericFailure{code: ConnectionError.failedToConnect, '
              'message: gatt error}')),
          allOf(startsWith("Couldn't connect to the recorder."),
              contains('Close the Plaud app')));
      expect(describePlaudError(Exception('Bluetooth is turned off')),
          'Turn Bluetooth on and try again.');
    });

    test('a busy recorder says to stop the recording on the recorder', () {
      expect(describePlaudError(StateError('recorder busy')),
          'Stop the recording on the recorder first. Then try again.');
      expect(plaudStopRecordingHint,
          'Stop the recording on the recorder first.');
    });

    test('a failed handshake hints at a recording and at pairing, not "busy"',
        () {
      final text = describePlaudError(
          TimeoutException('no wrapped-key response (key not enrolled?)'));
      expect(text, contains('If it is recording'));
      expect(text, contains('sign in to Plaud again'));
      expect(text, isNot(contains('busy')));
    });

    test('WiFi fast transfer failures suggest turning off VPN or fast transfer',
        () {
      expect(describePlaudError(StateError('could not join PLAUD688B')),
          startsWith("Couldn't join the recorder's WiFi."));
      expect(plaudVpnHint, 'If a VPN is on, turn it off and try again.');
      expect(describePlaudError(StateError('could not join PLAUD688B')),
          contains(plaudVpnHint));
      expect(describePlaudError(StateError('recorder refused WiFi (status 3)')),
          contains(plaudVpnHint));
      expect(describePlaudError(StateError('recorder refused WiFi (status 3)')),
          startsWith("Fast transfer didn't work."));
      expect(
          describePlaudError(
              TimeoutException('the recorder did not connect over WiFi')),
          startsWith("Fast transfer didn't work."));
    });

    test('a lost live recording link keeps its advice', () {
      expect(
          describePlaudError(StateError('lost the connection to the recorder; '
              'it keeps recording until you stop it on the recorder, then '
              'sync')),
          startsWith('Lost the connection to the recorder.'));
    });

    test('missing key errors point to signing in again', () {
      expect(describePlaudError(StateError('no RSA key loaded')),
          endsWith('Sign in to Plaud again to fetch the key.'));
      expect(
          describePlaudError(StateError(
              'Could not decrypt recording abc with the loaded Plaud key.')),
          endsWith('Sign in to Plaud again to fetch the key.'));
    });

    test('anything unknown is a generic retry, never a Dart prefix', () {
      final msg = describePlaudError(StateError('weird internal thing'));
      expect(msg, 'Something went wrong. Try again.');
      expect(msg, isNot(contains('Bad state')));
      expect(describePlaudError(const FormatException('x')),
          'Something went wrong. Try again.');
    });
  });

  group('isPlaudNetworkError / isPlaudRateLimit', () {
    test('only a missing response counts as a network error', () {
      expect(isPlaudNetworkError(_dio()), isTrue);
      expect(isPlaudNetworkError(_dio(status: 500)), isFalse);
      expect(isPlaudNetworkError(StateError('x')), isFalse);
    });

    test('rate limit by status or message', () {
      expect(isPlaudRateLimit(_dio(status: 429)), isTrue);
      expect(isPlaudRateLimit(PlaudApiException('x', status: 429)), isTrue);
      expect(isPlaudRateLimit(PlaudApiException('Too many requests')), isTrue);
      expect(isPlaudRateLimit(PlaudApiException('wrong code')), isFalse);
    });
  });
}
