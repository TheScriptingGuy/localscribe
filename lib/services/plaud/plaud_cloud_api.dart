import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../ble/plaud_crypto.dart';

/// Logs every request/response via `dart:developer.log` (visible in `adb logcat`
/// even in release builds) so a failing endpoint can be identified precisely.
class _LoggingInterceptor extends Interceptor {
  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    developer.log('REQ ${options.method} ${options.uri} body=${_trim(options.data)}',
        name: 'PlaudApi');
    handler.next(options);
  }

  @override
  void onResponse(Response response, ResponseInterceptorHandler handler) {
    developer.log(
        'RES ${response.requestOptions.method} ${response.requestOptions.uri} '
        '-> ${response.statusCode} body=${_trim(response.data)}',
        name: 'PlaudApi');
    handler.next(response);
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    developer.log(
        'ERR ${err.requestOptions.method} ${err.requestOptions.uri} '
        '-> ${err.response?.statusCode} ${err.type.name} body=${_trim(err.response?.data)}',
        name: 'PlaudApi');
    handler.next(err);
  }

  static String _trim(dynamic v) {
    final s = (v == null) ? '' : v.toString();
    return s.length > 300 ? '${s.substring(0, 300)}…' : s;
  }
}

/// Consumer Plaud cloud API (`https://api-euc1.plaud.ai` — the Europe Central
/// regional host the Plaud app actually uses, confirmed from its own `[REQ]`/`[RES]`
/// logcat lines; `api.plaud.ai` is the US default). LocalScribe uses it only for the
/// *optional* "sign in to Plaud and load the existing key" path: log in with the
/// user's own Plaud account and fetch the escrowed e2ee key for an already-bound
/// recorder, so recordings can be decrypted without re-enrolling.
///
/// Endpoints reverse-engineered from the app (see findings/plaud-consumer-api.md).
/// Login uses `loginSecure`, which RSA-encrypts the password with the server public
/// key from `/config/security` (`pass_pub_key`) and sends only the encrypted form —
/// matching the app — falling back to plaintext only if that config is unavailable.
class PlaudSession {
  final String accessToken;
  final String refreshToken;
  final String tokenType;
  /// Lifetime of the access token in seconds (`ut_expires_in`); 0 if unknown.
  final int expiresIn;
  final String userId;

  PlaudSession({
    required this.accessToken,
    required this.refreshToken,
    this.tokenType = 'bearer',
    this.expiresIn = 0,
    this.userId = '',
  });

  /// When the access token stops working, counted from [now]; null if the
  /// response gave no lifetime.
  DateTime? expiryFrom(DateTime now) =>
      expiresIn > 0 ? now.add(Duration(seconds: expiresIn)) : null;
}

/// The Plaud API reports errors in the response body (`status`/`code` != 0)
/// while still returning HTTP 200, so this surfaces those as a real exception.
class PlaudApiException implements Exception {
  PlaudApiException(this.message, {this.status});
  final String message;

  /// The `status` the API answered with, when the error came from one.
  final int? status;

  /// True when the API rejected the access token (so a refresh may fix it).
  /// The exact status Plaud uses for an expired token has not been captured;
  /// this matches 401 / -401 and messages about an invalid or expired token.
  bool get isAuthFailure =>
      status == 401 ||
      status == -401 ||
      RegExp(r'unauthori[sz]ed|(invalid|expired).{0,20}token|token.{0,20}(invalid|expired)',
              caseSensitive: false)
          .hasMatch(message);

  @override
  String toString() => message;
}

/// True when [e] means the access token was rejected: HTTP 401, or a
/// [PlaudApiException] that [PlaudApiException.isAuthFailure].
bool isPlaudAuthFailure(Object e) =>
    (e is DioException && e.response?.statusCode == 401) ||
    (e is PlaudApiException && e.isAuthFailure);

/// Thrown by [PlaudCloudApi.login] when the account has two-step verification
/// on (`status: 10001`, `msg: "MFA required"`). The UI should prompt for a
/// 6-digit code and call [PlaudCloudApi.mfaVerifyCode] with [preToken] — or,
/// if the user wants the email code instead of [defaultMethod] (normally
/// `totp`), call [PlaudCloudApi.mfaSendCode] first to have Plaud email it.
class PlaudMfaRequired implements Exception {
  PlaudMfaRequired({
    required this.preToken,
    required this.availableMethods,
    required this.defaultMethod,
    this.emailMasked = '',
    this.expiresIn = 0,
  });

  /// Short-lived token identifying this login attempt (~10 minutes); sent
  /// alongside the 6-digit code to [PlaudCloudApi.mfaVerifyCode].
  final String preToken;

  /// e.g. `['totp', 'email', 'recovery_code']`.
  final List<String> availableMethods;
  final String defaultMethod;
  final String emailMasked;
  final int expiresIn;

  bool get hasTotp => availableMethods.contains('totp');
  bool get hasEmail => availableMethods.contains('email');

  /// A one-time backup code can be used (`recovery_code` is listed).
  bool get hasRecoveryCode => availableMethods.contains('recovery_code');

  @override
  String toString() => 'PlaudMfaRequired(methods: $availableMethods)';
}

/// Key material extracted from the cloud for one already-bound recorder.
class PlaudCloudKeys {
  final String? userId;
  final String? privateKeyPem; // user e2ee RSA private key (PEM)
  final String? publicKeyPem; // user e2ee RSA public key (PEM)
  final String? snSignature; // per-device serial signature
  final Uint8List? devicePublicKey; // 256-byte recorder public key, if the cloud returns it

  PlaudCloudKeys({
    this.userId,
    this.privateKeyPem,
    this.publicKeyPem,
    this.snSignature,
    this.devicePublicKey,
  });
}

/// One recorder bound to the account, as returned by `/device-app/device/list`.
class PlaudAccountDevice {
  final String sn;
  final String name;
  final String model;
  final int versionNumber;

  PlaudAccountDevice({
    required this.sn,
    required this.name,
    this.model = '',
    this.versionNumber = 0,
  });

  /// First three digits of the serial identify the model (`888` = Note,
  /// `881` = Note Pro, `882` = NotePin S, `860` = Plaud One).
  String get modelLabel {
    switch (sn.length >= 3 ? sn.substring(0, 3) : '') {
      case '881':
        return 'Note Pro';
      case '882':
        return 'NotePin S';
      case '880':
        return 'NotePin';
      case '860':
        return 'Plaud One';
      default:
        return 'Plaud Note';
    }
  }
}

/// The full account payload for the "sign in & pair all" flow: the shared e2ee
/// RSA key plus every bound recorder and its per-serial 256-byte SN signature.
class PlaudCloudAccount {
  final String? userId;
  final String? accessToken;
  final String? refreshToken;
  final String? privateKeyPem;
  final String? publicKeyPem;
  final List<PlaudAccountDevice> devices;
  final Map<String, Uint8List> deviceKeys; // serial -> 256-byte SN signature

  /// When [accessToken] stops working; null if the sign-in gave no lifetime.
  final DateTime? tokenExpiry;

  PlaudCloudAccount({
    this.userId,
    this.accessToken,
    this.refreshToken,
    this.tokenExpiry,
    this.privateKeyPem,
    this.publicKeyPem,
    this.devices = const [],
    this.deviceKeys = const {},
  });
}

/// One recording in the account's cloud library (`/file/simple/web`).
class PlaudCloudRecording {
  final String id;
  final String filename;
  final int filesize;
  final int durationMs;
  final int startTimeMs;
  final String serialNumber;

  PlaudCloudRecording({
    required this.id,
    this.filename = '',
    this.filesize = 0,
    this.durationMs = 0,
    this.startTimeMs = 0,
    this.serialNumber = '',
  });
}

class PlaudCloudApi {
  PlaudCloudApi({String? baseUrl, Dio? dio})
      : baseUrl = baseUrl ?? 'https://api-euc1.plaud.ai',
        _dio = dio ??
            (Dio(BaseOptions(
              baseUrl: baseUrl ?? 'https://api-euc1.plaud.ai',
              connectTimeout: const Duration(seconds: 15),
              receiveTimeout: const Duration(seconds: 20),
              headers: const {'Content-Type': 'application/json'},
            ))..interceptors.add(_LoggingInterceptor()));

  final String baseUrl;
  final Dio _dio;

  /// Fernet key the API uses to encrypt responses when `X-Encrypt-Response: 1`
  /// is sent (standard Fernet, 32 bytes). Extracted from the app (class `wng.b`,
  /// 7 joined parts) and verified live.
  static const String _fernetKey =
      '8rRmMCskL3NaUiGr-UsmEEeI8NKH-ZfeGbpRGqSLpuI=';

  /// Sign in with email + password.
  ///
  /// `POST /auth/access-token` (form-encoded) with the password sealed with the
  /// server's secp256k1 public key from `/config/security`
  /// (`password_encrypted=true`, `client_id=web`) — no plaintext password. The
  /// response is **flat** (no `data` wrapper) and reports errors via `status`
  /// while still answering HTTP 200 (`status:-2` = wrong password).
  ///
  /// Throws [PlaudMfaRequired] (`status: 10001`) when the account has
  /// two-step verification on; finish signing in with [mfaVerifyCode] (with
  /// `method: 'totp'` for the authenticator app, or [mfaSendCode] first and the
  /// default `'email'` method for the emailed code).
  Future<PlaudSession> login(String email, String password) async {
    final sec = await fetchSecurityConfig();
    final pub = sec['pass_pub_key'];
    if (pub is! String || pub.isEmpty) {
      throw PlaudApiException('Plaud returned no pass_pub_key to seal the password');
    }
    final sealed = PlaudCrypto.encryptPasswordSecp256k1(pub, password);
    // Encode the form body explicitly (rather than relying on dio's Map
    // transformer) so the base64 `+`/`/`/`=` in the sealed password survive.
    final body = 'username=${Uri.encodeQueryComponent(email)}'
        '&password=${Uri.encodeQueryComponent(sealed)}'
        '&client_id=web'
        '&password_encrypted=true';
    final resp = await _dio.post<dynamic>(
      '/auth/access-token',
      data: body,
      options: Options(contentType: Headers.formUrlEncodedContentType),
    );
    final d = _data(resp.data);
    final status = _int(d['status']);
    if (status == 10001) {
      final methods = (d['available_methods'] as List?)
              ?.map((e) => e.toString())
              .toList() ??
          const <String>[];
      throw PlaudMfaRequired(
        preToken: _str(d['pre_token']),
        availableMethods: methods,
        defaultMethod:
            _str(d['method'], fallback: methods.isNotEmpty ? methods.first : 'totp'),
        emailMasked: _str(d['email_masked']),
        expiresIn: _int(d['expires_in']),
      );
    }
    if (status != 0) {
      throw PlaudApiException(
          'Plaud login failed (status $status): ${_str(d['msg'])}');
    }
    return PlaudSession(
      accessToken: _str(d['access_token']),
      refreshToken: _str(d['refresh_token']),
      tokenType: _str(d['token_type'], fallback: 'bearer'),
      expiresIn: _int(d['ut_expires_in']),
      userId: _str(d['uid']),
    );
  }

  /// Email the MFA code for a login in progress (`POST /auth/mfa/send-code`,
  /// body `{"pre_token": preToken}`) — used when the user picks "Code from
  /// email" instead of typing a TOTP code. Returns the masked email address
  /// and how long the code is valid for; throws [PlaudApiException] if
  /// `cooldown_remaining` means it's too soon to resend.
  Future<Map<String, dynamic>> mfaSendCode(String preToken) async {
    final resp = await _dio.post<dynamic>(
      '/auth/mfa/send-code',
      data: <String, dynamic>{'pre_token': preToken},
    );
    final d = _data(resp.data);
    final status = _int(d['status']);
    if (status != 0) {
      throw PlaudApiException(
          'Plaud MFA send-code failed (status $status): ${_str(d['msg'])}',
          status: status);
    }
    return d;
  }

  /// Finish a login that required MFA. The endpoint depends on [method]:
  ///
  /// * `'totp'` (authenticator app): `POST /user-app/no-auth/auth/mfa/verify-totp`
  ///   with `{"pre_token", "code"}` and no Authorization header. No send-code
  ///   call is made first. (Sending a TOTP code to verify-code instead fails
  ///   with status -2100 "code expired, please resend".)
  /// * `'email'` (the default): [mfaSendCode] first, then
  ///   `POST /auth/mfa/verify-code` with `{"pre_token", "code"}`.
  ///
  /// * `'recovery'` (a one-time backup code, `recovery_code` in
  ///   `available_methods`): sent to `/auth/mfa/verify-code` like an email
  ///   code. UNVERIFIED: the backup-code verify endpoint and body were never
  ///   captured, so this is a guess that the email endpoint accepts it.
  ///
  /// All answer with the same flat session shape (`access_token`,
  /// `refresh_token`, `uid`, `ut_expires_in`, ...). Errors throw
  /// [PlaudApiException] carrying the API `status`.
  Future<PlaudSession> mfaVerifyCode(String preToken, String code,
      {String method = 'email'}) async {
    final isTotp = method == 'totp';
    // 'email' and 'recovery' (unverified, see above) share verify-code.
    final path = isTotp
        ? '/user-app/no-auth/auth/mfa/verify-totp'
        : '/auth/mfa/verify-code';
    final resp = await _dio.post<dynamic>(
      path,
      data: <String, dynamic>{'pre_token': preToken, 'code': code},
    );
    final d = _data(resp.data);
    final status = _int(d['status']);
    if (status != 0) {
      throw PlaudApiException(
          'Plaud MFA ${isTotp ? 'verify-totp' : 'verify-code'} failed '
          '(status $status): ${_str(d['msg'])}',
          status: status);
    }
    return PlaudSession(
      accessToken: _str(d['access_token']),
      refreshToken: _str(d['refresh_token']),
      tokenType: _str(d['token_type'], fallback: 'bearer'),
      expiresIn: _int(d['ut_expires_in']),
      userId: _str(d['uid']),
    );
  }

  /// Server security config: `pass_pub_key` + `pass_algorithm`.
  Future<Map<String, dynamic>> fetchSecurityConfig() async {
    final resp = await _dio.get<dynamic>('/config/security');
    return _data(resp.data);
  }

  /// Sign in (password sealed with secp256k1 ECIES inside `login`).
  Future<PlaudSession> loginSecure(String email, String password) =>
      login(email, password);

  /// Refresh the access token.
  ///
  /// The response shape has not been captured yet. Login answers with
  /// `ut_expires_in` (access token lifetime), so that is read first, falling
  /// back to `expires_in`. The old refresh token is kept if no new one comes
  /// back.
  Future<PlaudSession> refresh(String refreshToken) async {
    final resp = await _dio.post<dynamic>(
      '/auth/refresh-access-token',
      data: <String, dynamic>{'refresh_token': refreshToken},
    );
    final d = _data(resp.data);
    final status = _int(d['status']);
    if (status != 0) {
      throw PlaudApiException(
          'Plaud token refresh failed (status $status): ${_str(d['msg'])}',
          status: status);
    }
    final access = _str(d['access_token']);
    if (access.isEmpty) {
      throw PlaudApiException('Plaud token refresh returned no access token');
    }
    final ut = _int(d['ut_expires_in']);
    final newRefresh = _str(d['refresh_token']);
    return PlaudSession(
      accessToken: access,
      refreshToken: newRefresh.isEmpty ? refreshToken : newRefresh,
      tokenType: _str(d['token_type'], fallback: 'bearer'),
      expiresIn: ut > 0 ? ut : _int(d['expires_in']),
      userId: _str(d['uid']),
    );
  }

  /// Sign one or more device serials (`/device/sn-sign`). Requires
  /// `X-Encrypt-Response: 1`; the body is a Fernet token, decrypted here.
  /// Returns `data.signature[serial]` = base64 of the 256-byte SN signature.
  Future<Map<String, dynamic>> snSign(String accessToken, List<String> serials) async {
    final resp = await _dio.post<dynamic>(
      '/device/sn-sign',
      data: <String, dynamic>{'sns': serials},
      options: Options(
        headers: _auth(accessToken),
        responseType: ResponseType.plain,
      ),
    );
    return _fernetData(resp.data);
  }

  /// Fetch the escrowed e2ee RSA key pair (`/e2ee/gen_key`; `/e2ee/get_key` is
  /// gone). Fernet-decrypted. Returns `data.private_key_base64` /
  /// `public_key_base64` (base64 of RSA-2048 PEM text).
  Future<Map<String, dynamic>> e2eeGetKey(String accessToken) async {
    final resp = await _dio.post<dynamic>(
      '/e2ee/gen_key',
      options: Options(
        headers: _auth(accessToken),
        responseType: ResponseType.plain,
      ),
    );
    return _fernetData(resp.data);
  }

  /// List every recorder bound to the account. The Plaud app uses
  /// `GET /device-app/device/list`; the web API exposes the same data at
  /// `GET /device/list` (returns `data_devices` without the `key` wrapper).
  /// Both are tried so a user-token from `/auth/access-token` works either way.
  /// Response is `{data_devices:[{key:{sn,name,model,version_number,…}}]}`.
  Future<List<PlaudAccountDevice>> listDevices(String accessToken) async {
    Object? lastErr;
    for (final path in const ['/device-app/device/list', '/device/list']) {
      try {
        final resp = await _dio.get<dynamic>(
          path,
          options: Options(
            headers: _auth(accessToken),
            responseType: ResponseType.plain,
          ),
        );
        final d = _fernetOrJson(resp.data);
        final status = _int(d['status']);
        if (status != 0) {
          throw PlaudApiException(
              'Plaud device list failed (status $status): ${_str(d['msg'])}',
              status: status);
        }
        final list = d['data_devices'];
        if (list is! List) {
          throw PlaudApiException('Plaud device list: missing data_devices');
        }
        final out = <PlaudAccountDevice>[];
        for (final e in list) {
          if (e is! Map) continue;
          final m = Map<String, dynamic>.from(e);
          final key = m['key'];
          final v = (key is Map) ? Map<String, dynamic>.from(key) : m;
          final sn = _str(v['sn']);
          if (sn.isEmpty) continue;
          out.add(PlaudAccountDevice(
            sn: sn,
            name: _str(v['name'], fallback: 'Plaud Note'),
            model: _str(v['model']),
            versionNumber: _int(v['version_number']),
          ));
        }
        return out;
      } catch (e) {
        // A rejected token will fail on the other path too; let the caller refresh.
        if (isPlaudAuthFailure(e)) rethrow;
        lastErr = e;
      }
    }
    throw PlaudApiException('Plaud device list failed: $lastErr');
  }

  /// List the account's cloud recordings (`GET /file/simple/web`). The audio is
  /// already decrypted server-side (MP3), so no e2ee key is needed to play it.
  Future<List<PlaudCloudRecording>> listRecordings(String accessToken,
      {int skip = 0, int limit = 99999}) async {
    final resp = await _dio.get<dynamic>(
      '/file/simple/web?skip=$skip&limit=$limit&is_trash=0&sort_by=edit_time&is_desc=true',
      options: Options(
        headers: _auth(accessToken),
        responseType: ResponseType.plain,
      ),
    );
    final d = _fernetOrJson(resp.data);
    final status = _int(d['status']);
    if (status != 0) {
      throw PlaudApiException(
          'Plaud file list failed (status $status): ${_str(d['msg'])}',
          status: status);
    }
    final list = d['data_file_list'];
    if (list is! List) return const [];
    final out = <PlaudCloudRecording>[];
    for (final e in list) {
      if (e is! Map) continue;
      final m = Map<String, dynamic>.from(e);
      final id = _str(m['id']);
      if (id.isEmpty) continue;
      out.add(PlaudCloudRecording(
        id: id,
        filename: _str(m['filename']),
        filesize: _int(m['filesize']),
        durationMs: _int(m['duration']),
        startTimeMs: _int(m['start_time']),
        serialNumber: _str(m['serial_number']),
      ));
    }
    return out;
  }

  /// Get a presigned download URL for one recording (`GET /file/temp-url/{id}`).
  Future<String> getTempUrl(String accessToken, String fileId) async {
    final resp = await _dio.get<dynamic>(
      '/file/temp-url/$fileId?is_opus=1',
      options: Options(
        headers: _auth(accessToken),
        responseType: ResponseType.plain,
      ),
    );
    final d = _fernetOrJson(resp.data);
    final status = _int(d['status']);
    if (status != 0) {
      throw PlaudApiException(
          'Plaud temp-url failed (status $status): ${_str(d['msg'])}',
          status: status);
    }
    final url = _str(d['temp_url_opus']);
    return url.isNotEmpty ? url : _str(d['temp_url']);
  }

  /// High-level "pair all" flow: sign in, fetch the shared e2ee key, list every
  /// bound recorder, and sign each serial so its 256-byte SN signature is
  /// available for the BLE handshake. Devices whose signature cannot be fetched
  /// are still listed (just without key material).
  ///
  /// Throws [PlaudMfaRequired] when the account has two-step verification on —
  /// callers that want to handle that (rather than fail the whole sign-in)
  /// should call [loginSecure] themselves, resolve the challenge with
  /// [mfaVerifyCode], and finish pairing with [accountFromSession].
  Future<PlaudCloudAccount> loadAccount(String email, String password) async {
    final session = await loginSecure(email, password);
    return accountFromSession(session);
  }

  /// The second half of [loadAccount]: given an already-established session
  /// (from [loginSecure] or, after a two-step-verification challenge, from
  /// [mfaVerifyCode]), fetch the shared e2ee key and pair every bound
  /// recorder.
  Future<PlaudCloudAccount> accountFromSession(PlaudSession session) async {
    Map<String, dynamic> e2ee = const {};
    try {
      e2ee = await e2eeGetKey(session.accessToken);
    } catch (_) {/* key may already be inside sn-sign for some accounts */}

    final devices = await listDevices(session.accessToken);
    final deviceKeys = <String, Uint8List>{};
    for (final dev in devices) {
      try {
        final sign = await snSign(session.accessToken, <String>[dev.sn]);
        final sigMap = sign['signature'];
        if (sigMap is Map) {
          final v = sigMap[dev.sn];
          if (v is String && v.isNotEmpty) {
            final bytes = _tryB64(v);
            if (bytes != null && bytes.length == 256) deviceKeys[dev.sn] = bytes;
          }
        }
      } catch (_) {/* skip devices whose signature is not available */}
    }

    return PlaudCloudAccount(
      userId: session.userId.isNotEmpty ? session.userId : null,
      accessToken: session.accessToken,
      refreshToken: session.refreshToken.isEmpty ? null : session.refreshToken,
      tokenExpiry: session.expiryFrom(DateTime.now()),
      privateKeyPem:
          _b64Pem(e2ee, const ['private_key_base64', 'private_key', 'user_key']),
      publicKeyPem: _b64Pem(e2ee, const ['public_key_base64', 'public_key']),
      devices: devices,
      deviceKeys: deviceKeys,
    );
  }

  /// High-level flow: sign in, then fetch the SN signature + e2ee key for
  /// `serial`. Response shapes are verified against the live API.
  Future<PlaudCloudKeys> loadExistingKey(String email, String password, String serial) async {
    final session = await loginSecure(email, password);
    final sign = await snSign(session.accessToken, <String>[serial]);

    String? snSignature;
    Uint8List? deviceKey;
    final sigMap = sign['signature'];
    if (sigMap is Map) {
      final v = sigMap[serial];
      if (v is String && v.isNotEmpty) {
        snSignature = v;
        final bytes = _tryB64(v);
        if (bytes != null && bytes.length == 256) deviceKey = bytes;
      }
    }

    Map<String, dynamic> e2ee = const {};
    try {
      e2ee = await e2eeGetKey(session.accessToken);
    } catch (_) {/* key may already be inside sn-sign for some accounts */}

    return PlaudCloudKeys(
      userId: session.userId.isNotEmpty ? session.userId : null,
      privateKeyPem:
          _b64Pem(e2ee, const ['private_key_base64', 'private_key', 'user_key']),
      publicKeyPem: _b64Pem(e2ee, const ['public_key_base64', 'public_key']),
      snSignature: snSignature,
      devicePublicKey: deviceKey,
    );
  }

  Map<String, String> _auth(String token) => {
        'Authorization': 'Bearer $token',
        'X-Encrypt-Response': '1',
      };

  /// Fernet-decrypt a plain response body and parse it as the `{status,data}`
  /// envelope (merging `data` over the top level via `_data`).
  Map<String, dynamic> _fernetData(dynamic body) {
    final token = body is String ? body : body.toString();
    final json = PlaudCrypto.fernetDecrypt(token, _fernetKey);
    return _data(jsonDecode(json));
  }

  /// Decrypt a Fernet token if the body looks like one, else parse as JSON.
  Map<String, dynamic> _fernetOrJson(dynamic body) {
    final s = (body is String ? body : body.toString()).trim();
    if (s.startsWith('gAAAA')) return _fernetData(s);
    try {
      return _data(jsonDecode(s));
    } catch (_) {
      return const <String, dynamic>{};
    }
  }

  /// Decode a field that is base64(PEM text) back to the PEM string.
  static String? _b64Pem(Map<String, dynamic> m, List<String> keys) {
    for (final k in keys) {
      final v = m[k];
      if (v is String && v.isNotEmpty) {
        if (v.contains('BEGIN')) return v;
        final bytes = _tryB64(v.replaceAll(RegExp(r'\s'), ''));
        if (bytes != null) {
          final s = utf8.decode(bytes);
          if (s.contains('BEGIN')) return s;
        }
      }
    }
    return null;
  }

  static Uint8List? _tryB64(String s) {
    try {
      return base64Decode(s);
    } catch (_) {
      return null;
    }
  }

  /// Best-effort flatten of the standard `{code,msg,data:{...}}` envelope: merge
  /// `data` over the top-level map so callers can read fields either way.
  static Map<String, dynamic> _data(dynamic raw) {
    if (raw is Map<String, dynamic>) {
      final inner = raw['data'];
      if (inner is Map<String, dynamic>) return <String, dynamic>{...raw, ...inner};
      return raw;
    }
    return const <String, dynamic>{};
  }

  static String _str(dynamic v, {String fallback = ''}) =>
      (v == null) ? fallback : v.toString();

  static int _int(dynamic v) => (v is num) ? v.toInt() : int.tryParse('$v') ?? 0;

  static String? _firstStr(Map<String, dynamic> m, List<String> keys) {
    for (final k in keys) {
      final v = m[k];
      if (v is String && v.isNotEmpty) return v;
    }
    return null;
  }

  /// Normalise a base64- or PEM-encoded RSA key into a PEM string.
  static String? _keyPem(Map<String, dynamic> m, List<String> keys,
      {bool isPrivate = false}) {
    final header = isPrivate ? 'PRIVATE KEY' : 'PUBLIC KEY';
    for (final k in keys) {
      final v = m[k];
      if (v is String && v.isNotEmpty) {
        if (v.contains('BEGIN')) return v;
        final b64 = v.replaceAll(RegExp(r'\s'), '');
        if (_looksLikeBase64(b64)) {
          return '-----BEGIN $header-----\n$b64\n-----END $header-----';
        }
        return v;
      }
    }
    return null;
  }

  /// Candidate 256-byte recorder public key (device key written via `20 FE 03`).
  static Uint8List? _deviceKey(Map<String, dynamic> m) {
    for (final k in const ['device_public_key', 'sn_public_key', 'device_public_key_base64']) {
      final v = m[k];
      if (v is String && v.isNotEmpty) {
        final clean = v.replaceAll(RegExp(r'\s'), '');
        if (_looksLikeBase64(clean) || RegExp(r'^[0-9a-fA-F]{512}$').hasMatch(clean)) {
          final bytes = _looksLikeBase64(clean)
              ? base64Decode(clean)
              : _unhex(clean);
          if (bytes.length == 256) return bytes;
        }
      }
    }
    return null;
  }

  static bool _looksLikeBase64(String s) =>
      RegExp(r'^[A-Za-z0-9+/]+={0,2}$').hasMatch(s);

  static Uint8List _unhex(String s) {
    final out = Uint8List(s.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      out[i] = int.parse(s.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return out;
  }
}
