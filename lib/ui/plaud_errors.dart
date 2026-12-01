import 'dart:io';

import 'package:dio/dio.dart';

import '../services/ble/plaud_device.dart';
import '../services/plaud/plaud_auth.dart';
import '../services/plaud/plaud_cloud_api.dart';

/// Turns whatever a Plaud call threw into one or two short plain sentences for
/// the user, in Plaud's own wording where it has one. The raw exception text
/// is not lost: callers keep logging it (`debugPrint`, the session log).
///
/// The cases come from the real throw sites in `services/plaud` and
/// `services/ble`; anything unrecognised becomes a generic retry hint rather
/// than a status number or a Dart exception prefix.
String describePlaudError(Object e) {
  if (e is PlaudSessionExpired) return PlaudSessionExpired.message;
  if (e is PlaudSyncCancelled) return 'Cancelled.';
  if (e is PlaudMfaRequired) {
    return 'Two-step verification is needed to sign in.';
  }
  if (isPlaudRateLimit(e)) return 'Too many attempts. Try again later.';
  if (isPlaudNetworkError(e)) return "Couldn't reach Plaud. Check your connection.";

  if (e is DioException) return _describeHttp(e);
  if (e is PlaudApiException) return _describeApi(e);

  final text = _textOf(e).toLowerCase();
  return _describeDevice(text) ?? _describeBluetooth(text) ?? _tryAgain;
}

/// The official Plaud app keeps the recorder's Bluetooth connection while it
/// runs, and a connected recorder stops advertising, so it cannot be found.
const plaudNotFoundHint =
    'Not showing up? Close the Plaud app, it may be connected to your recorder.';

/// Shown when the recorder is busy recording, or when the secure handshake
/// fails (a recorder that is recording does not take part in it).
const plaudStopRecordingHint = 'Stop the recording on the recorder first.';

/// Added to the failures of the WiFi link (fast transfer): a VPN on the phone
/// can keep it from joining the recorder's own network.
const plaudVpnHint = 'If a VPN is on, turn it off and try again.';

const _closeBy = 'Keep the recorder close to your phone and try again.';
const _closeApp = 'Not working? Close the Plaud app, it may be connected to '
    'your recorder.';
const _tryAgain = 'Something went wrong. Try again.';
const _noKey = 'Sign in to Plaud again to fetch the key.';

/// True when [e] is a connection failure rather than an answer from Plaud:
/// no response at all (offline, DNS, TLS, timeout) from the HTTP client.
bool isPlaudNetworkError(Object e) =>
    (e is DioException &&
        e.response == null &&
        e.type != DioExceptionType.cancel) ||
    e is SocketException ||
    e is HandshakeException;

/// True when Plaud (or the HTTP layer) said to slow down.
bool isPlaudRateLimit(Object e) {
  if (e is DioException && e.response?.statusCode == 429) return true;
  if (e is PlaudApiException) {
    if (e.status == 429 || e.status == -429) return true;
    return _rateLimitText.hasMatch(e.message);
  }
  return false;
}

final _rateLimitText = RegExp(
    r'too many|rate.?limit|too frequent|try again later|exceed(ed)? .{0,20}(limit|attempt)',
    caseSensitive: false);

/// What to show for the last failure of a BLE [session]: the friendly text
/// when it ended in an error, else its own status message.
String plaudSessionMessage(PlaudDeviceSession session) {
  final err = session.lastError;
  if (session.status == PlaudStatus.error && err != null) {
    return describePlaudError(err);
  }
  return session.message;
}

String _textOf(Object e) => e is StateError ? e.message : '$e';

String _describeHttp(DioException e) {
  final code = e.response?.statusCode;
  if (code == 401 || code == 403) return PlaudSessionExpired.message;
  if (code != null && code >= 500) {
    return 'Plaud is having trouble right now. Try again later.';
  }
  return "Plaud didn't accept the request. Try again later.";
}

String _describeApi(PlaudApiException e) {
  final msg = e.message;
  final lower = msg.toLowerCase();
  if (e.isAuthFailure) return PlaudSessionExpired.message;
  // Login: `{"status":-2,"msg":"wrong account or password"}`.
  if (e.status == -2 || lower.contains('wrong account or password')) {
    return "That email or password isn't right.";
  }
  // `-2100 "code expired, please resend"`.
  if (e.status == -2100 || lower.contains('expired')) {
    return 'Code expired. Request a new one.';
  }
  if (lower.contains('invalid') && lower.contains('code')) {
    return "That code didn't work. Check it and try again.";
  }
  if (lower.contains('no pass_pub_key')) {
    return "Couldn't start a secure sign-in with Plaud. Try again.";
  }
  final server = _serverMessage(msg);
  if (server != null) return 'Plaud said: $server.';
  return "Plaud couldn't complete that. Try again later.";
}

/// The `msg` Plaud put after `(status N): ` in an exception text, when short
/// enough to show.
String? _serverMessage(String text) {
  final m = RegExp(r'\(status -?\d+\):\s*(.+)$').firstMatch(text.trim());
  final s = m?.group(1)?.trim();
  if (s == null || s.isEmpty || s.length > 80) return null;
  return s.endsWith('.') ? s.substring(0, s.length - 1) : s;
}

/// Failures from the recorder itself (BLE session, WiFi link), matched on the
/// messages thrown in `plaud_device.dart` and `plaud_wifi.dart`. [text] is
/// lower case.
String? _describeDevice(String text) {
  if (text.contains('busy') || text.contains('already recording')) {
    return '$plaudStopRecordingHint Then try again.';
  }
  if (text.contains('lost the connection to the recorder')) {
    return 'Lost the connection to the recorder. It keeps recording until you '
        'stop it on the recorder; then sync.';
  }
  if (text.contains('not nearby') ||
      (text.contains('recorder') && text.contains('not found'))) {
    if (text.contains('not on this account')) {
      return "Couldn't find that recorder. The one nearby isn't on this Plaud "
          'account.';
    }
    return "Couldn't find the recorder. $_closeBy $_closeApp";
  }
  if (text.contains('connect timeout')) {
    return "Couldn't connect to the recorder. $_closeBy $_closeApp";
  }
  // The handshake times out both when the recorder is recording (the
  // recorder's state reply is not decoded, so busy can't be told apart) and
  // when this phone's key was never enrolled.
  if (text.contains('wrapped-key') || text.contains('key not enrolled')) {
    return "Couldn't set up a secure link with the recorder. If it is "
        'recording, ${plaudStopRecordingHint.toLowerCase()} Otherwise sign in '
        'to Plaud again to pair this phone, then try again.';
  }
  if (text.contains('mac check failed')) {
    return 'The recorder connection was interrupted. $_closeBy';
  }
  if (text.contains('could not join')) {
    return "Couldn't join the recorder's WiFi. $plaudVpnHint Or turn off fast "
        'transfer in Options.';
  }
  if (text.contains('wifi') ||
      text.contains('recorder refused')) {
    return "Fast transfer didn't work. $plaudVpnHint Or turn off fast transfer "
        'in Options.';
  }
  if (text.contains('no reply to op') ||
      text.contains('no file-list response') ||
      text.contains('unexpected start reply')) {
    return "The recorder didn't answer. $_closeBy";
  }
  if (text.contains('no rsa key loaded') ||
      text.contains('no plaud key is loaded')) {
    return 'This phone has no key for the recorder. $_noKey';
  }
  if (text.contains('could not decrypt')) {
    return "Couldn't decrypt a recording with the key on this phone. $_noKey";
  }
  if (text.contains('no e2ee key returned')) {
    return "Plaud didn't return an encryption key for this account.";
  }
  if (text.contains('no user id')) {
    return "Plaud didn't return your account id. Try signing in again.";
  }
  return null;
}

/// Failures from the Bluetooth stack (permissions, adapter off, connection
/// errors from `flutter_reactive_ble`), matched on their text.
String? _describeBluetooth(String text) {
  if (text.contains('permission')) {
    return 'Bluetooth permission is required.';
  }
  if (RegExp(r'bluetooth.{0,30}(off|disabled|not enabled|unavailable)|adapter')
      .hasMatch(text)) {
    return 'Turn Bluetooth on and try again.';
  }
  if (RegExp(r'genericfailure|connectionerror|failedtoconnect|gatt|scanfailure|'
          r'bluetooth')
      .hasMatch(text)) {
    return "Couldn't connect to the recorder. $_closeBy $_closeApp";
  }
  return null;
}
