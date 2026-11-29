import 'dart:developer' as developer;

import 'package:dio/dio.dart';

import '../ble/plaud_credentials.dart';
import 'plaud_cloud_api.dart';

/// Thrown when an account's Plaud sign-in can no longer be renewed (the
/// refresh token was rejected or is missing). The message is meant for the
/// user as it is.
class PlaudSessionExpired implements Exception {
  const PlaudSessionExpired();

  static const message = 'Your Plaud sign-in expired, please sign in again.';

  @override
  String toString() => message;
}

/// Keeps the Plaud cloud access token of an account usable: the token only
/// lasts a day (`ut_expires_in` 86400 s), the refresh token about 300 days.
class PlaudAuth {
  PlaudAuth({
    required this.save,
    Future<PlaudSession> Function(PlaudAccount account)? refresh,
    DateTime Function()? now,
  })  : _refresh = refresh ?? _refreshWithApi,
        _now = now ?? DateTime.now;

  /// Persists the credentials after a refresh (`PlaudCredentials.save`).
  final Future<void> Function() save;
  final Future<PlaudSession> Function(PlaudAccount account) _refresh;
  final DateTime Function() _now;

  /// A token that expires within this long is renewed before it is used.
  static const renewBefore = Duration(minutes: 5);

  /// Assumed lifetime when a refresh answer carries none (its shape has not
  /// been captured); short, so a wrong guess only costs an extra refresh.
  static const unknownLifetime = Duration(hours: 1);

  final _inflight = <String, Future<void>>{};

  static Future<PlaudSession> _refreshWithApi(PlaudAccount a) =>
      PlaudCloudApi(baseUrl: a.apiBase).refresh(a.refreshToken ?? '');

  bool _has(String? s) => s != null && s.isNotEmpty;

  /// True when the token is known to be good for at least [renewBefore].
  bool _isFresh(PlaudAccount a) {
    final exp = a.tokenExpiry;
    return _has(a.accessToken) &&
        exp != null &&
        exp.isAfter(_now().add(renewBefore));
  }

  /// True when the token may still work: present, and not known to be expired.
  bool _isUsable(PlaudAccount a) {
    final exp = a.tokenExpiry;
    return _has(a.accessToken) && (exp == null || exp.isAfter(_now()));
  }

  /// An access token for [account] that is valid now. Refreshes it first when
  /// its expiry is unknown (an account saved before expiry was tracked) or
  /// within [renewBefore], and saves the new tokens.
  ///
  /// Throws [PlaudSessionExpired] when it cannot be renewed. If only the
  /// network is down, a token that may still be valid is returned as it is.
  Future<String> validAccessToken(PlaudAccount account) async {
    if (_isFresh(account)) return account.accessToken!;
    if (!_has(account.refreshToken)) {
      if (_isUsable(account)) return account.accessToken!;
      throw const PlaudSessionExpired();
    }
    try {
      await _renew(account);
      return account.accessToken!;
    } catch (e) {
      if (_isNetworkError(e)) {
        if (_isUsable(account)) return account.accessToken!;
        rethrow;
      }
      throw const PlaudSessionExpired();
    }
  }

  /// Runs [call] with a valid access token. If Plaud rejects the token anyway
  /// (HTTP 401 or an invalid-token status), refreshes once and retries once;
  /// a second rejection becomes [PlaudSessionExpired].
  Future<T> run<T>(
      PlaudAccount account, Future<T> Function(String token) call) async {
    final token = await validAccessToken(account);
    try {
      return await call(token);
    } catch (e) {
      if (!isPlaudAuthFailure(e)) rethrow;
    }
    if (!_has(account.refreshToken)) throw const PlaudSessionExpired();
    try {
      await _renew(account);
    } catch (e) {
      if (_isNetworkError(e)) rethrow;
      throw const PlaudSessionExpired();
    }
    try {
      return await call(account.accessToken!);
    } catch (e) {
      if (isPlaudAuthFailure(e)) throw const PlaudSessionExpired();
      rethrow;
    }
  }

  static bool _isNetworkError(Object e) =>
      e is DioException && e.response == null;

  /// One refresh at a time per account (parallel callers share it): a refresh
  /// token may be single-use.
  Future<void> _renew(PlaudAccount account) =>
      _inflight[account.userId] ??= _doRenew(account).whenComplete(() {
        // A block body: returning the removed future would make it wait on
        // itself.
        _inflight.remove(account.userId);
      });

  Future<void> _doRenew(PlaudAccount account) async {
    final s = await _refresh(account);
    final now = _now();
    account.accessToken = s.accessToken;
    if (s.refreshToken.isNotEmpty) account.refreshToken = s.refreshToken;
    account.tokenExpiry = s.expiryFrom(now) ?? now.add(unknownLifetime);
    try {
      await save();
    } catch (e) {
      // The new tokens are in memory for this run; the next one refreshes again.
      developer.log('could not save refreshed Plaud tokens: $e',
          name: 'PlaudAuth');
    }
  }
}
