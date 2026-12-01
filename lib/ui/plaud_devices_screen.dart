import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show TextInput;
import 'package:flutter_reactive_ble/flutter_reactive_ble.dart';
import 'package:just_audio/just_audio.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:provider/provider.dart';

import '../models/recording.dart';
import '../services/ble/plaud_container.dart';
import '../services/ble/plaud_credentials.dart';
import '../services/ble/plaud_crypto.dart';
import '../services/ble/plaud_device.dart';
import '../services/ble/plaud_import.dart';
import '../services/library/recording_store.dart';
import '../services/plaud/plaud_auth.dart';
import '../services/plaud/plaud_cloud_api.dart';
import '../services/plaud/plaud_cloud_progress.dart';
import 'mfa_code.dart';
import 'plaud_device_text.dart';
import 'plaud_errors.dart';
import 'plaud_device_screen.dart';
import 'theme.dart';

/// Plaud account + devices. Sign in once with email/password and every recorder
/// bound to the account is paired (its SN signature + the shared e2ee key are
/// fetched and stored). The list shows which devices are paired (key material
/// present) and which are physically nearby (advertising over BLE).
class PlaudDevicesScreen extends StatefulWidget {
  const PlaudDevicesScreen({super.key});

  @override
  State<PlaudDevicesScreen> createState() => _PlaudDevicesScreenState();
}

class _PlaudDevicesScreenState extends State<PlaudDevicesScreen> {
  final _emailCtrl = TextEditingController();
  final _passwordCtrl = TextEditingController();
  final _ble = FlutterReactiveBle();
  StreamSubscription<DiscoveredDevice>? _scanSub;

  bool _busy = false;
  bool _adding = false;
  bool _showPassword = false;
  bool _scanning = false;

  /// True once a scan has run to its end (not cut short), so the hint about a
  /// recorder that did not show up is not shown before there is a result.
  bool _scanDone = false;
  String? _error;

  /// The latest cloud sync's progress or result, and the account it ran for.
  PlaudCloudProgress? _cloud;
  String? _cloudAccountId;
  final Set<String> _nearbyIds = {};
  final Set<String> _nearbySerials = {};
  final Set<String> _checkingBattery = {};
  final Set<String> _closingWifi = {};

  /// True while a background refresh (one short scan, then a battery read per
  /// nearby recorder) or a manual battery check owns Bluetooth, so nothing
  /// else starts a scan or connection next to it.
  bool _bleBusy = false;
  bool _abortAuto = false;
  bool _refreshAgain = false;
  PlaudDeviceSession? _batterySession;

  @override
  void initState() {
    super.initState();
    // Fill in battery for nearby recorders without the user asking.
    WidgetsBinding.instance.addPostFrameCallback((_) => _autoRefresh());
  }

  @override
  void dispose() {
    _abortBattery();
    _emailCtrl.dispose();
    _passwordCtrl.dispose();
    _scanSub?.cancel();
    super.dispose();
  }

  Future<bool> _ensurePermissions() async {
    final res = await [
      Permission.bluetoothScan,
      Permission.bluetoothConnect,
      Permission.locationWhenInUse,
    ].request();
    return res[Permission.bluetoothScan]?.isGranted != false &&
        res[Permission.bluetoothConnect]?.isGranted != false &&
        (res[Permission.locationWhenInUse]?.isGranted ?? true);
  }

  Future<void> _signIn() async {
    final email = _emailCtrl.text.trim();
    final password = _passwordCtrl.text;
    if (email.isEmpty || password.isEmpty) {
      setState(() => _error = 'Email and password are required.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final api = PlaudCloudApi();
      PlaudSession session;
      try {
        session = await api.loginSecure(email, password);
      } on PlaudMfaRequired catch (mfa) {
        final resolved = await _resolveMfa(api, mfa);
        if (resolved == null) {
          // User cancelled the code prompt — leave the sign-in form as-is.
          if (mounted) setState(() => _busy = false);
          return;
        }
        session = resolved;
      }
      final acc = await api.accountFromSession(session);
      if (!mounted) return;
      final pem = acc.privateKeyPem;
      if (pem == null || pem.isEmpty) {
        throw StateError(
            'No e2ee key returned by Plaud (account has no escrowed key yet?).');
      }
      final userId = acc.userId;
      if (userId == null || userId.isEmpty) {
        throw StateError('Plaud returned no user id for this account.');
      }
      final cred = context.read<PlaudCredentials>();
      final devs = <PlaudDeviceCred>[];
      // Signing in again replaces the account, so carry over what was learned
      // about its recorders (battery, last sync).
      final before = cred.accountById(userId)?.devices ?? const [];
      for (final d in acc.devices) {
        PlaudDeviceCred? prev;
        for (final b in before) {
          if (b.serial == d.sn) prev = b;
        }
        devs.add(PlaudDeviceCred(
          serial: d.sn,
          name: d.name.isEmpty ? d.modelLabel : d.name,
          publicKey: acc.deviceKeys[d.sn] ?? Uint8List(256),
          battery: prev?.battery,
          lastSyncAt: prev?.lastSyncAt,
        ));
      }
      // Signing in again with an account already here refreshes it in place;
      // a different account is added next to the others.
      await cred.upsertAccount(PlaudAccount(
        userId: userId,
        email: email,
        accessToken: acc.accessToken,
        refreshToken: acc.refreshToken,
        tokenExpiry: acc.tokenExpiry,
        rsaPrivateKeyPem: pem,
        devices: devs,
      ));
      // Tell the autofill service the sign-in worked so it offers to save.
      TextInput.finishAutofillContext(shouldSave: true);
      if (!mounted) return;
      _emailCtrl.clear();
      _passwordCtrl.clear();
      setState(() {
        _busy = false;
        _adding = false;
        _showPassword = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('Signed in as $email — paired ${devs.length} '
              'Plaud device(s)')));
    } catch (e) {
      debugPrint('Plaud sign-in failed: $e');
      // Don't let the password manager save credentials that just failed.
      TextInput.finishAutofillContext(shouldSave: false);
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = describePlaudError(e);
      });
    }
  }

  /// Prompts for the 6-digit two-step-verification code after [PlaudCloudApi
  /// .loginSecure] throws [PlaudMfaRequired]. Returns the completed session, or
  /// null if the user cancelled or the sign-in attempt expired (in which case
  /// the form shows a message and the user taps Sign in again).
  Future<PlaudSession?> _resolveMfa(PlaudCloudApi api, PlaudMfaRequired mfa) async {
    final result = await showDialog<Object?>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => _MfaDialog(api: api, mfa: mfa),
    );
    if (result is PlaudSession) return result;
    if (result is _MfaExpired && mounted) {
      setState(() => _error = _mfaExpiredMessage);
    }
    return null;
  }

  Future<void> _scanNearby() async {
    if (_scanning || _bleBusy) return;
    final ok = await _ensurePermissions();
    if (!ok) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('Bluetooth/Location permission is required')));
      }
      return;
    }
    if (!mounted || _scanning || _bleBusy) return;
    _abortAuto = false;
    await _scanFor(const Duration(seconds: 8));
  }

  /// Scans for [duration] (or until [_abortAuto]) and fills [_nearbyIds] and
  /// [_nearbySerials]. The caller has checked permissions and that nothing
  /// else is scanning.
  Future<void> _scanFor(Duration duration) async {
    if (!mounted) return;
    setState(() {
      _scanning = true;
      _scanDone = false;
      _nearbyIds.clear();
      _nearbySerials.clear();
    });
    _scanSub = _ble
        .scanForDevices(
          withServices: const [],
          scanMode: ScanMode.lowLatency,
        )
        .listen((d) {
      var changed = false;
      if (d.name.startsWith('PLAUD') && _nearbyIds.add(d.id)) {
        changed = true;
      }
      final serial = _serialIn(d.manufacturerData);
      if (serial != null && _nearbySerials.add(serial)) {
        changed = true;
      }
      if (changed && mounted) setState(() {});
    }, onError: (_) {});
    final end = DateTime.now().add(duration);
    while (DateTime.now().isBefore(end) && !_abortAuto && mounted) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    await _scanSub?.cancel();
    _scanSub = null;
    if (mounted) {
      setState(() {
        _scanning = false;
        _scanDone = !_abortAuto;
      });
    }
  }

  /// Brings the cloud recordings of [account] that are not in the library yet
  /// into it, or, with [only], just those (a retry of earlier failures).
  Future<void> _syncCloud(PlaudAccount account,
      {List<PlaudCloudRecording>? only}) async {
    if ((account.accessToken ?? '').isEmpty &&
        (account.refreshToken ?? '').isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Sign in to Plaud first.')));
      return;
    }
    // Renews the day-long access token (and retries once on a rejected one)
    // using the refresh token, so cloud sync keeps working without a new
    // password and MFA code.
    final auth = PlaudAuth(save: context.read<PlaudCredentials>().save);
    final store = context.read<RecordingStore>();
    final progress = PlaudCloudProgress(retry: only != null);
    void tick() {
      if (mounted) setState(() {});
    }

    setState(() {
      _busy = true;
      _error = null;
      _cloud = progress;
      _cloudAccountId = account.userId;
    });
    try {
      final api = PlaudCloudApi(baseUrl: account.apiBase);
      List<PlaudCloudRecording> todo;
      if (only != null) {
        todo = only;
      } else {
        final recs = await auth.run(account, (t) => api.listRecordings(t));
        // Newest first (start at the most recent recording).
        recs.sort((a, b) => b.startTimeMs.compareTo(a.startTimeMs));
        // Skip what an earlier cloud sync already brought in.
        final have = store.plaudCloudIds;
        todo = [
          for (final r in recs)
            if (!have.contains(r.id)) r,
        ];
      }
      progress.start(todo.length);
      tick();
      final tmp = await getTemporaryDirectory();
      final dio = Dio();
      for (var i = 0; i < todo.length; i++) {
        final r = todo[i];
        progress.begin(r);
        tick();
        try {
          await _importCloudRecording(account, auth, api, dio, store, tmp, r);
          progress.succeeded();
        } on PlaudSessionExpired catch (e) {
          // No point trying the remaining files with a dead sign-in.
          progress.failedAll(todo.skip(i), describePlaudError(e));
          break;
        } catch (e) {
          debugPrint('Plaud cloud recording ${r.id} failed: $e');
          progress.failed(r, describePlaudError(e));
        }
        tick();
      }
      progress.finish();
      if (!mounted) return;
      setState(() => _busy = false);
    } catch (e) {
      debugPrint('Plaud cloud sync failed: $e');
      if (!mounted) return;
      setState(() {
        _busy = false;
        _cloud = null;
        _error = describePlaudError(e);
      });
    }
  }

  /// The cloud sync status under [a]'s button: "Downloading 3 of 12…" with a
  /// bar while it runs, then the result inline ("Nothing new", or what was
  /// synced and the files that failed, with a Retry).
  List<Widget> _cloudStatus(PlaudAccount a) {
    final c = _cloud;
    if (c == null || _cloudAccountId != a.userId) return const [];
    final muted = TextStyle(color: context.colors.muted, fontSize: 13);
    return [
      Padding(
        padding: const EdgeInsets.fromLTRB(4, 8, 4, 0),
        child: Row(children: [
          Expanded(
            child: Text(c.text,
                style: c.finished
                    ? const TextStyle(fontWeight: FontWeight.w600)
                    : muted),
          ),
          if (c.finished)
            IconButton(
              tooltip: 'Dismiss',
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.close, size: 18),
              onPressed: () => setState(() => _cloud = null),
            ),
        ]),
      ),
      if (c.running)
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 6, 4, 0),
          child: LinearProgressIndicator(value: c.fraction),
        ),
      if (c.finished && c.failures.isNotEmpty) ...[
        for (final f in c.failures.take(5))
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 4, 4, 0),
            child: Text('${f.label}: ${f.message}',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: context.colors.danger, fontSize: 13)),
          ),
        if (c.failures.length > 5)
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 4, 4, 0),
            child: Text('and ${c.failures.length - 5} more', style: muted),
          ),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            onPressed: _busy ? null : () => _syncCloud(a, only: c.retryList),
            icon: const Icon(Icons.refresh, size: 18),
            label: Text('Retry ${c.failures.length} failed'),
          ),
        ),
      ],
    ];
  }

  /// Downloads one cloud recording of [account] and adds it to the library.
  Future<void> _importCloudRecording(
      PlaudAccount account,
      PlaudAuth auth,
      PlaudCloudApi api,
      Dio dio,
      RecordingStore store,
      Directory tmp,
      PlaudCloudRecording r) async {
    final url = await auth.run(account, (t) => api.getTempUrl(t, r.id));
    final resp = await dio.get<List<int>>(url,
        options: Options(responseType: ResponseType.bytes));
    final bytes = Uint8List.fromList(resp.data!);
    final head = bytes
        .take(16)
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join(' ');
    developer.log(
        'cloud file ${r.id}: ${bytes.length} B, '
        'type=${resp.headers.value('content-type')}, head=$head',
        name: 'PlaudSync');

    var durationMs = r.durationMs;
    var markers = const <RecordingMarker>[];
    File f;
    final container = PlaudContainer(bytes);
    if (container.looksValid) {
      // Private Cloud Sync stores the recorder's end-to-end encrypted
      // PLAUD.AI container as-is; unmask it with the account's RSA key,
      // exactly like a BLE download.
      final pem = account.rsaPrivateKeyPem;
      if (pem == null || pem.isEmpty) {
        throw StateError(
            'Recording ${r.id} is end-to-end encrypted, but no Plaud key '
            'is loaded. Sign in again to fetch it.');
      }
      final audio = container.decode(PlaudCrypto.privateKeyFromPem(pem));
      if (audio.packets.isEmpty) {
        throw StateError(
            'Could not decrypt recording ${r.id} with the loaded Plaud key.');
      }
      durationMs = audio.durationMs;
      markers = recorderMarkers(audio.markMs);
      f = File(p.join(tmp.path, 'plaud_${r.id}.opus'));
      await f.writeAsBytes(PlaudContainer.oggOpusOf(audio.packets),
          flush: true);
    } else if (_isRawPlaudOpus(bytes)) {
      // The cloud usually serves the recorder's audio already decrypted
      // but still as bare 80-byte Opus units (no container). Wrap them in
      // Ogg so the player and transcriber can read them.
      final packets = <Uint8List>[];
      final marks = <int>[];
      for (var off = 0;
          off + PlaudContainer.unitSize <= bytes.length;
          off += PlaudContainer.unitSize) {
        final pkt = Uint8List.fromList(
            bytes.sublist(off, off + PlaudContainer.unitSize));
        if (pkt[0] == PlaudContainer.markToc) {
          marks.add(packets.length * PlaudContainer.unitMs);
          pkt[0] = _plaudToc;
        }
        packets.add(pkt);
      }
      durationMs = packets.length * PlaudContainer.unitMs;
      markers = recorderMarkers(marks);
      f = File(p.join(tmp.path, 'plaud_${r.id}.opus'));
      await f.writeAsBytes(PlaudContainer.oggOpusOf(packets), flush: true);
    } else {
      f = File(p.join(tmp.path, 'plaud_${r.id}${_audioExt(bytes)}'));
      await f.writeAsBytes(bytes, flush: true);
    }
    // The file list carries the duration (ms); fall back to probing the
    // file if the server didn't report one.
    if (durationMs <= 0) {
      final probe = AudioPlayer();
      try {
        durationMs = (await probe.setFilePath(f.path))?.inMilliseconds ?? 0;
      } catch (_) {
        // Unknown to the player; still transcribable.
      } finally {
        await probe.dispose();
      }
    }
    await store.add(
      f,
      title: r.filename.isEmpty ? r.id : r.filename,
      source: RecordingSource.plaud,
      durationMs: durationMs,
      markers: markers,
      createdAt: r.startTimeMs > 0
          ? DateTime.fromMillisecondsSinceEpoch(r.startTimeMs)
          : null,
      move: true,
      plaudAccountId: account.userId,
      plaudSerial: r.serialNumber.isEmpty ? null : r.serialNumber,
      plaudCloudId: r.id,
    );
  }

  /// Opus TOC of every Plaud recorder packet (CELT WB, mono, 20 ms).
  static const int _plaudToc = 0xb8;

  /// Bare Plaud Opus stream: a whole number of 80-byte units, each starting
  /// with the recorder's TOC (or the highlight-mark TOC). Checks every unit,
  /// so a random file can't pass by chance.
  static bool _isRawPlaudOpus(Uint8List b) {
    const n = PlaudContainer.unitSize;
    if (b.isEmpty || b.length % n != 0) return false;
    for (var off = 0; off < b.length; off += n) {
      final toc = b[off];
      if (toc != _plaudToc && toc != PlaudContainer.markToc) return false;
    }
    return true;
  }

  /// Pick a file extension from the audio's magic bytes. `is_opus=1` returns
  /// Ogg Opus, not MP3, and a wrong extension trips up decoders.
  static String _audioExt(Uint8List b) {
    bool at(int o, List<int> sig) {
      if (b.length < o + sig.length) return false;
      for (var i = 0; i < sig.length; i++) {
        if (b[o + i] != sig[i]) return false;
      }
      return true;
    }

    if (at(0, const [0x4F, 0x67, 0x67, 0x53])) return '.ogg'; // OggS
    if (at(0, const [0x52, 0x49, 0x46, 0x46])) return '.wav'; // RIFF
    if (at(4, const [0x66, 0x74, 0x79, 0x70])) return '.m4a'; // ftyp
    return '.mp3';
  }

  /// Pull a device serial out of the manufacturer data. It's 9 raw binary
  /// bytes at a fixed offset (bytes 11-19), not ASCII text — hex-encode them
  /// directly. See `PlaudDevice._serialIn` for the live capture that proved
  /// this offset.
  String? _serialIn(Uint8List data) {
    if (data.length < 20) return null;
    final sb = StringBuffer();
    for (var i = 11; i < 20; i++) {
      sb.write(data[i].toRadixString(16).padLeft(2, '0'));
    }
    return sb.toString().toUpperCase();
  }

  @override
  Widget build(BuildContext context) {
    final cred = context.watch<PlaudCredentials>();
    return Scaffold(
      appBar: AppBar(title: const Text('Plaud devices')),
      body: (!cred.hasAccounts || _adding)
          ? _signInBody(cred)
          : _accountsBody(cred),
    );
  }

  Widget _signInBody(PlaudCredentials cred) => ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text(
            cred.hasAccounts
                ? 'Add another Plaud account. Its recorders are paired next to '
                    'the ones you already have.'
                : 'Sign in to Plaud to pair every recorder on your account.',
            style: TextStyle(color: context.colors.muted, height: 1.4),
          ),
          const SizedBox(height: 8),
          Text(
            'Your password is sealed with the Plaud server key before it leaves '
            'this device, and only your escrowed e2ee key + device signatures '
            'are stored here. Nothing is sent to LocalScribe.',
            style: TextStyle(
                color: context.colors.faint, height: 1.4, fontSize: 13),
          ),
          const SizedBox(height: 20),
          // Grouping the two fields lets password managers (Bitwarden,
          // 1Password, Google, Samsung Pass, …) fill both at once and offer to
          // save the credentials after a successful sign-in.
          AutofillGroup(
            child: Column(
              children: [
                TextField(
                  controller: _emailCtrl,
                  keyboardType: TextInputType.emailAddress,
                  textInputAction: TextInputAction.next,
                  autocorrect: false,
                  autofillHints: const [
                    AutofillHints.username,
                    AutofillHints.email,
                  ],
                  decoration: const InputDecoration(
                      labelText: 'Plaud account email',
                      border: OutlineInputBorder()),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _passwordCtrl,
                  obscureText: !_showPassword,
                  autocorrect: false,
                  enableSuggestions: false,
                  textInputAction: TextInputAction.done,
                  autofillHints: const [AutofillHints.password],
                  onSubmitted: (_) => _busy ? null : _signIn(),
                  decoration: InputDecoration(
                    labelText: 'Password',
                    border: const OutlineInputBorder(),
                    suffixIcon: IconButton(
                      tooltip:
                          _showPassword ? 'Hide password' : 'Show password',
                      icon: Icon(_showPassword
                          ? Icons.visibility_off_outlined
                          : Icons.visibility_outlined),
                      onPressed: () =>
                          setState(() => _showPassword = !_showPassword),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: _busy ? null : _signIn,
            icon: const Icon(Icons.cloud_done_outlined),
            label: Text(_busy ? 'Signing in…' : 'Sign in & pair devices'),
          ),
          if (cred.hasAccounts)
            TextButton(
              onPressed: _busy
                  ? null
                  : () => setState(() {
                        _adding = false;
                        _error = null;
                      }),
              child: const Text('Cancel'),
            ),
          if (_error != null) ...[
            const SizedBox(height: 12),
            Text(_error!, style: TextStyle(color: context.colors.danger)),
          ],
        ],
      );

  Widget _accountsBody(PlaudCredentials cred) => ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '${cred.accounts.length} Plaud account(s) · '
                  '${cred.devices.length} device(s)',
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
              ),
              TextButton.icon(
                onPressed: (_scanning || _bleBusy) ? null : _scanNearby,
                icon: Icon(_scanning ? Icons.bluetooth_searching : Icons.radar),
                label: Text(_scanning ? 'Scanning…' : 'Scan nearby'),
              ),
            ],
          ),
          if (_scanning || _nearbyIds.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                _scanning
                    ? 'Looking for nearby recorders…'
                    : 'Nearby: ${_nearbyIds.length} recorder(s) advertising',
                style: TextStyle(color: context.colors.muted),
              ),
            ),
          if (_scanDone &&
              !_scanning &&
              cred.devices
                  .any((d) => _isPaired(d) && !_nearbySerials.contains(d.serial)))
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                plaudNotFoundHint,
                style: TextStyle(color: context.colors.muted, fontSize: 12),
              ),
            ),
          for (final a in cred.accounts) ..._accountSection(a),
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: _busy
                ? null
                : () => setState(() {
                      _adding = true;
                      _error = null;
                    }),
            icon: const Icon(Icons.person_add_alt_1_outlined),
            label: const Text('Add another Plaud account'),
          ),
          if (_error != null) ...[
            const SizedBox(height: 12),
            Text(_error!, style: TextStyle(color: context.colors.danger)),
          ],
        ],
      );

  /// One signed-in account: header with sign out, its recorders, its cloud sync.
  List<Widget> _accountSection(PlaudAccount a) => [
        const SizedBox(height: 8),
        Row(
          children: [
            Icon(Icons.account_circle_outlined, color: context.colors.muted),
            const SizedBox(width: 8),
            Expanded(
              child: Text.rich(
                TextSpan(children: [
                  TextSpan(text: a.label),
                  if (a.email.isEmpty && a.shortId.isNotEmpty)
                    TextSpan(
                        text: '  ${a.shortId}',
                        style: TextStyle(
                            color: context.colors.muted,
                            fontSize: 13,
                            fontWeight: FontWeight.w400)),
                ]),
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                    fontSize: 15, fontWeight: FontWeight.w600),
              ),
            ),
            IconButton(
              tooltip: 'Sign out of ${a.fullLabel}',
              icon: Icon(Icons.logout, color: context.colors.danger),
              onPressed: () => _confirmSignOut(a),
            ),
          ],
        ),
        const SizedBox(height: 4),
        if (a.devices.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 16),
            child: Text('No devices on this account.',
                style: TextStyle(color: context.colors.muted)),
          )
        else
          ...a.devices.map(_deviceCard),
        OutlinedButton.icon(
          onPressed: _busy ? null : () => _syncCloud(a),
          icon: const Icon(Icons.cloud_download_outlined),
          label: Text(_busy ? 'Syncing…' : 'Sync recordings from Plaud cloud'),
        ),
        ..._cloudStatus(a),
        const SizedBox(height: 8),
        const Divider(),
      ];

  Future<void> _confirmSignOut(PlaudAccount a) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Sign out of ${a.fullLabel}?'),
        content: const Text('Its recorders are removed from this phone. '
            'Recordings already in your library stay.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel')),
          TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Sign out')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await context.read<PlaudCredentials>().removeAccount(a.userId);
    if (mounted) setState(() {});
  }

  bool _isPaired(PlaudDeviceCred d) =>
      d.publicKey.length == 256 && d.publicKey.any((b) => b != 0);

  /// Permissions already granted and Bluetooth on; never prompts.
  Future<bool> _canScanQuietly() async {
    if (!(await Permission.bluetoothScan.status).isGranted) return false;
    if (!(await Permission.bluetoothConnect.status).isGranted) return false;
    try {
      final st = await _ble.statusStream
          .firstWhere((s) => s != BleStatus.unknown)
          .timeout(const Duration(seconds: 2));
      return st == BleStatus.ready;
    } catch (_) {
      // No status reported in time: let the scan itself fail quietly.
      return true;
    }
  }

  /// Runs ONE short scan and reads battery and charging of every paired
  /// recorder it sees. Called when the screen opens and after a sync. Skips
  /// quietly when something else is using Bluetooth, permissions are missing
  /// or Bluetooth is off.
  Future<void> _autoRefresh() async {
    if (!mounted || _busy) return;
    if (_bleBusy) {
      _refreshAgain = true;
      return;
    }
    if (_scanning) return;
    final cred = context.read<PlaudCredentials>();
    final targets = <(PlaudAccount, PlaudDeviceCred)>[
      for (final a in cred.accounts)
        if (a.rsaPrivateKeyPem?.isNotEmpty ?? false)
          for (final d in a.devices)
            if (_isPaired(d)) (a, d),
    ];
    if (targets.isEmpty) return;
    if (!await _canScanQuietly()) return;
    if (!mounted || _bleBusy || _scanning) return;
    _abortAuto = false;
    setState(() => _bleBusy = true);
    try {
      await _scanFor(const Duration(seconds: 5));
      for (final (a, d) in targets) {
        if (_abortAuto || !mounted) break;
        if (!_nearbySerials.contains(d.serial)) continue;
        await _readStatus(a, d);
      }
    } catch (e) {
      debugPrint('Plaud auto refresh failed: $e');
    } finally {
      if (mounted) setState(() => _bleBusy = false);
    }
    if (_refreshAgain && mounted) {
      _refreshAgain = false;
      _autoRefresh();
    }
  }

  /// Reads one recorder's battery and charging state and caches it.
  Future<void> _readStatus(PlaudAccount account, PlaudDeviceCred d) async {
    if (_checkingBattery.contains(d.serial)) return;
    final store = context.read<PlaudCredentials>();
    setState(() => _checkingBattery.add(d.serial));
    final session = PlaudDeviceSession()
      ..onWifiClosePending = store.setWifiClosePending;
    _batterySession = session;
    try {
      final b = await session.readBattery(d, account: account);
      if (b != null) {
        await store.recordBattery(
            d.serial,
            PlaudBatteryReading(
                level: b.level, charging: b.charging, readAt: DateTime.now()));
      }
    } catch (e) {
      debugPrint('Plaud battery read failed: $e');
    } finally {
      _disposeBattery(session);
      if (mounted) setState(() => _checkingBattery.remove(d.serial));
    }
  }

  void _disposeBattery(PlaudDeviceSession s) {
    if (identical(_batterySession, s)) {
      _batterySession = null;
      s.dispose();
    }
  }

  /// Stops a running refresh so the screen on top (a sync) has Bluetooth to
  /// itself; the read in flight is dropped.
  void _abortBattery() {
    _abortAuto = true;
    final s = _batterySession;
    if (s != null) _disposeBattery(s);
  }

  /// Manual refresh of one recorder (tap on its battery line).
  Future<void> _checkBattery(PlaudDeviceCred d) async {
    if (_bleBusy || _scanning) return;
    final account = context.read<PlaudCredentials>().accountFor(d.serial);
    if (account == null) return;
    if (!await _ensurePermissions()) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('Bluetooth/Location permission is required')));
      }
      return;
    }
    if (!mounted || _bleBusy || _scanning) return;
    _abortAuto = false;
    setState(() => _bleBusy = true);
    try {
      await _readStatus(account, d);
    } finally {
      if (mounted) setState(() => _bleBusy = false);
    }
  }

  /// "Turn off" on a recorder whose WiFi may still be on after a transfer:
  /// connects over Bluetooth and sends the close command.
  Future<void> _turnOffWifi(PlaudDeviceCred d) async {
    if (_bleBusy || _scanning || _closingWifi.contains(d.serial)) return;
    final store = context.read<PlaudCredentials>();
    final account = store.accountFor(d.serial);
    if (account == null) return;
    if (!await _ensurePermissions()) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('Bluetooth/Location permission is required')));
      }
      return;
    }
    if (!mounted || _bleBusy || _scanning) return;
    _abortAuto = false;
    setState(() {
      _bleBusy = true;
      _closingWifi.add(d.serial);
    });
    final session = PlaudDeviceSession()
      ..onWifiClosePending = store.setWifiClosePending;
    var ok = false;
    try {
      ok = await session.turnOffWifi(account, d);
    } finally {
      session.dispose();
      if (mounted) {
        setState(() {
          _bleBusy = false;
          _closingWifi.remove(d.serial);
        });
      }
    }
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(ok
              ? "The recorder's WiFi is off."
              : "Couldn't reach the recorder. While its WiFi is on it can't "
                  'be reached; it switches off by itself after about two '
                  'minutes. Try again then.')));
    }
  }

  /// Shown on a recorder whose WiFi may still be on after a transfer.
  Widget _wifiPendingLine(PlaudDeviceCred d) {
    final muted = TextStyle(color: context.colors.muted, fontSize: 13);
    final busy = _closingWifi.contains(d.serial);
    return Row(mainAxisSize: MainAxisSize.min, children: [
      Icon(Icons.wifi_tethering, size: 18, color: context.colors.danger),
      const SizedBox(width: 4),
      Flexible(
          child: Text('Recorder WiFi may still be on', style: muted)),
      const SizedBox(width: 4),
      if (busy)
        const SizedBox(
          width: 14,
          height: 14,
          child: CircularProgressIndicator(strokeWidth: 2),
        )
      else
        TextButton(
          style: TextButton.styleFrom(
              minimumSize: const Size(0, 32),
              padding: const EdgeInsets.symmetric(horizontal: 8),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap),
          onPressed: _bleBusy || _scanning ? null : () => _turnOffWifi(d),
          child: const Text('Turn off'),
        ),
    ]);
  }

  /// Opens the sync screen and, once it closes, refreshes the status (a sync
  /// leaves the recorder's battery and last-sync time changed).
  Future<void> _openSync(PlaudDeviceCred d) async {
    _abortBattery();
    await Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => PlaudDeviceScreen(serial: d.serial)));
    if (mounted) _autoRefresh();
  }

  /// "85% · charging" / "85% · 2 h ago", a spinner while reading, or a
  /// "Check battery" hint for a nearby recorder with no reading yet.
  Widget? _batteryLine(PlaudDeviceCred d, {required bool tappable}) {
    final muted = TextStyle(color: context.colors.muted, fontSize: 13);
    if (_checkingBattery.contains(d.serial)) {
      return Row(mainAxisSize: MainAxisSize.min, children: [
        const SizedBox(
          width: 14,
          height: 14,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
        const SizedBox(width: 6),
        Text('Reading battery…', style: muted),
      ]);
    }
    final b = d.battery;
    if (b == null && !tappable) return null;
    final low = b != null && b.level <= 15 && b.charging != true;
    final line = Row(mainAxisSize: MainAxisSize.min, children: [
      Icon(
          b == null
              ? Icons.battery_unknown
              : b.charging == true
                  ? Icons.battery_charging_full
                  : low
                      ? Icons.battery_alert
                      : Icons.battery_std,
          size: 18,
          color: low ? context.colors.danger : context.colors.muted),
      const SizedBox(width: 4),
      Text(b == null ? 'Check battery' : plaudBatteryLabel(b),
          style: low ? muted.copyWith(color: context.colors.danger) : muted),
    ]);
    if (!tappable || _bleBusy || _scanning) return line;
    return InkWell(
      borderRadius: BorderRadius.circular(6),
      onTap: () => _checkBattery(d),
      child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 2), child: line),
    );
  }

  Widget _deviceCard(PlaudDeviceCred d) {
    final paired = _isPaired(d);
    final nearby = _nearbySerials.contains(d.serial);
    final battery = _batteryLine(d, tappable: nearby && paired);
    final synced = d.lastSyncAt;
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: paired ? () => _openSync(d) : null,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          child: Row(
            children: [
              CircleAvatar(
                radius: 22,
                backgroundColor: context.colors.fill,
                foregroundColor: context.colors.text,
                child: const Icon(Icons.headphones_outlined),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(d.name,
                        style: const TextStyle(
                            fontSize: 16, fontWeight: FontWeight.w600)),
                    const SizedBox(height: 2),
                    Text(
                      plaudModelLine(
                          name: d.name,
                          model: _modelLabel(d.serial),
                          serial: d.serial),
                      style: TextStyle(color: context.colors.muted, fontSize: 13),
                    ),
                    if (battery != null) ...[
                      const SizedBox(height: 2),
                      battery,
                    ],
                    if (synced != null) ...[
                      const SizedBox(height: 2),
                      Text(plaudLastSyncLabel(synced),
                          style: TextStyle(
                              color: context.colors.muted, fontSize: 13)),
                    ],
                    if (d.wifiClosePending && paired) ...[
                      const SizedBox(height: 2),
                      _wifiPendingLine(d),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  paired
                      ? _badge('Paired', null, null)
                      : _badge('No key', context.colors.danger, Colors.white),
                  if (nearby) ...[
                    const SizedBox(height: 6),
                    _badge('Nearby', context.colors.text, context.colors.inverse),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  String _modelLabel(String serial) => plaudModelLabel(serial);

  Widget _badge(String label, Color? bg, Color? fg) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(
          color: bg ?? context.colors.fill,
          borderRadius: BorderRadius.circular(999),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: fg ?? context.colors.text,
            fontSize: 12,
            fontWeight: FontWeight.w600,
          ),
        ),
      );
}

const _mfaExpiredMessage = 'This sign-in attempt expired. Please sign in again.';

/// Dialog result meaning the pre_token (the ~10 minute sign-in attempt) expired.
class _MfaExpired {
  const _MfaExpired();
}

/// Two-step-verification prompt. A StatefulWidget (rather than a
/// StatefulBuilder) so the code field, timer and in-flight requests are owned
/// by one State and cleaned up with it; every async continuation checks
/// [State.mounted] before touching state or the navigator.
///
/// TOTP (authenticator app) goes straight to verify-totp with no send-code
/// call; the email method sends a code on entry and offers a resend with a
/// cooldown; a backup code goes to verify-code (unverified, see
/// [PlaudCloudApi.mfaVerifyCode]). "Use another method" lists the other
/// methods the account has.
///
/// A 6-digit code submits itself in the authenticator and email modes.
class _MfaDialog extends StatefulWidget {
  const _MfaDialog({required this.api, required this.mfa});

  final PlaudCloudApi api;
  final PlaudMfaRequired mfa;

  @override
  State<_MfaDialog> createState() => _MfaDialogState();
}

class _MfaDialogState extends State<_MfaDialog> {
  static const _defaultResendSeconds = 60;

  final _codeCtrl = TextEditingController();
  late String _method; // 'totp' | 'email' | 'recovery'
  bool _choosing = false; // showing the "another method" list
  late final DateTime _deadline;
  Timer? _timer;
  bool _sending = false;
  bool _verifying = false;
  bool _emailSent = false; // a code was emailed during this dialog
  int _cooldown = 0; // seconds until Resend is allowed
  String? _error;

  PlaudMfaRequired get _mfa => widget.mfa;

  @override
  void initState() {
    super.initState();
    final startTotp = _mfa.defaultMethod == 'totp' &&
        (_mfa.hasTotp || _mfa.availableMethods.isEmpty);
    _method = startTotp ? 'totp' : 'email';
    _deadline = DateTime.now()
        .add(Duration(seconds: _mfa.expiresIn > 0 ? _mfa.expiresIn : 600));
    _codeCtrl.addListener(() {
      if (mounted) setState(() {});
    });
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => _tick());
    if (_method == 'email') {
      // Email-only account (or email is the default): nobody has sent a code
      // yet, so do it now. Runs after the first frame so setState is legal.
      _sending = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _sendEmailCode();
      });
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _codeCtrl.dispose();
    super.dispose();
  }

  void _tick() {
    if (!mounted) return;
    if (!_verifying && DateTime.now().isAfter(_deadline)) {
      _expire();
      return;
    }
    if (_cooldown > 0) setState(() => _cooldown--);
  }

  void _expire() {
    _timer?.cancel();
    Navigator.of(context).pop(const _MfaExpired());
  }

  bool _isPreTokenExpired(Object e) {
    final text = StringBuffer('$e');
    if (e is DioException) text.write(' ${e.response?.data}');
    final t = text.toString();
    return RegExp(r'pre.?token', caseSensitive: false).hasMatch(t) &&
        RegExp(r'expire|invalid', caseSensitive: false).hasMatch(t);
  }

  bool _isCodeExpired(Object e) =>
      (e is PlaudApiException && e.status == -2100) ||
      RegExp(r'expired', caseSensitive: false).hasMatch('$e');

  Future<void> _sendEmailCode() async {
    setState(() {
      _sending = true;
      _error = null;
    });
    try {
      final d = await widget.api.mfaSendCode(_mfa.preToken);
      if (!mounted) return;
      final cd = d['cooldown_remaining'];
      final fromServer = cd is num ? cd.toInt() : int.tryParse('$cd') ?? 0;
      setState(() {
        _sending = false;
        _emailSent = true;
        _cooldown = fromServer > 0 ? fromServer : _defaultResendSeconds;
      });
    } catch (e) {
      debugPrint('Plaud MFA send-code failed: $e');
      if (!mounted) return;
      if (_isPreTokenExpired(e)) {
        _expire();
        return;
      }
      setState(() {
        _sending = false;
        if (isPlaudNetworkError(e) || isPlaudRateLimit(e)) {
          _error = describePlaudError(e);
        } else {
          // Typically a resend cooldown or a transient failure; let the user
          // retry shortly instead of hammering the endpoint.
          _error = "Couldn't send the code. Tap Resend code to try again.";
          if (_cooldown == 0) _cooldown = 15;
        }
      });
    }
  }

  Future<void> _submit() async {
    final code = _code;
    if (!_codeComplete(code) || _verifying) return;
    if (DateTime.now().isAfter(_deadline)) {
      _expire();
      return;
    }
    setState(() {
      _verifying = true;
      _error = null;
    });
    try {
      final session = await widget.api
          .mfaVerifyCode(_mfa.preToken, code, method: _method);
      if (!mounted) return;
      _timer?.cancel();
      Navigator.of(context).pop(session);
    } catch (e) {
      debugPrint('Plaud MFA verify ($_method) failed: $e');
      if (!mounted) return;
      if (_isPreTokenExpired(e)) {
        _expire();
        return;
      }
      setState(() {
        _verifying = false;
        if (isPlaudNetworkError(e) || isPlaudRateLimit(e)) {
          _error = describePlaudError(e);
        } else {
          // A wrong or expired code: start the field over.
          _codeCtrl.clear();
          _error = _method == 'email' && _isCodeExpired(e)
              ? 'That code has expired. Tap Resend code.'
              : "That code didn't work. Check it and try again.";
        }
      });
    }
  }

  bool get _isBackup => _method == 'recovery';

  /// The field's text, cleaned (digits only, or whitespace-free for a backup
  /// code).
  String get _code => normalizeMfaCode(_codeCtrl.text, backup: _isBackup);

  bool _codeComplete(String code) => _isBackup ? code.isNotEmpty : code.length == 6;

  /// Methods other than the current one that this sign-in offers, in the
  /// order authenticator, email, backup code.
  List<String> get _otherMethods => [
        if (_mfa.hasTotp && _method != 'totp') 'totp',
        if (_mfa.hasEmail && _method != 'email') 'email',
        if (_mfa.hasRecoveryCode && _method != 'recovery') 'recovery',
      ];

  static (String, String, IconData) _methodInfo(String m) => switch (m) {
        'totp' => (
            'Authenticator app',
            'Enter a code from your authenticator app',
            Icons.phonelink_lock_outlined
          ),
        'email' => (
            'Code from email',
            'Receive a one-time code by email',
            Icons.mail_outline
          ),
        _ => (
            'Use a backup code',
            'Use a one-time backup code',
            Icons.password_outlined
          ),
      };

  void _switchTo(String method) {
    setState(() {
      _method = method;
      _choosing = false;
      _error = null;
      _codeCtrl.clear();
    });
    if (method == 'email' && !_emailSent && !_sending) _sendEmailCode();
  }

  @override
  Widget build(BuildContext context) {
    if (_choosing) return _buildChoice(context);
    final isEmail = _method == 'email';
    final masked = _mfa.emailMasked.isEmpty ? 'your email' : _mfa.emailMasked;
    final valid = _codeComplete(_code);
    final others = _otherMethods;
    return AlertDialog(
      title: const Text('Verify your identity'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(_isBackup
              ? 'Enter one of your backup codes. Each works once.'
              : isEmail
                  ? (_emailSent
                      ? 'We sent a code to $masked.'
                      : _sending
                          ? 'Sending a code to $masked…'
                          : 'Enter the 6-digit code sent to $masked.')
                  : 'Enter the 6-digit code from your authenticator app.'),
          const SizedBox(height: 12),
          TextField(
            // A new field per mode, so the keyboard and autofill follow it.
            key: ValueKey(_method),
            controller: _codeCtrl,
            keyboardType:
                _isBackup ? TextInputType.visiblePassword : TextInputType.number,
            inputFormatters: [MfaCodeFormatter(backup: _isBackup)],
            autofillHints:
                _isBackup ? null : const [AutofillHints.oneTimeCode],
            autocorrect: false,
            enableSuggestions: false,
            autofocus: true,
            decoration: InputDecoration(
                labelText: _isBackup ? 'Backup code' : 'Code'),
            onChanged: (_) {
              // Six digits are a whole code: no need to tap Verify. (Backup
              // codes have no known length, so they are never auto-sent.)
              if (!_isBackup && _code.length == 6) _submit();
            },
            onSubmitted: (_) => valid ? _submit() : null,
          ),
          if (isEmail)
            TextButton(
              onPressed: (_sending || _verifying || _cooldown > 0)
                  ? null
                  : _sendEmailCode,
              child: Text(_sending
                  ? 'Sending…'
                  : _cooldown > 0
                      ? 'Resend code (${_cooldown}s)'
                      : 'Resend code'),
            ),
          if (others.isNotEmpty)
            TextButton(
              onPressed: (_sending || _verifying)
                  ? null
                  : () => setState(() {
                        _choosing = true;
                        _error = null;
                      }),
              child: const Text('Use another method'),
            ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(_error!, style: TextStyle(color: context.colors.danger)),
            ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: _verifying ? null : () => Navigator.of(context).pop(null),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: (_verifying || !valid) ? null : _submit,
          child: Text(_verifying ? 'Verifying…' : 'Verify'),
        ),
      ],
    );
  }

  /// "Use another method": the other methods this sign-in offers.
  Widget _buildChoice(BuildContext context) {
    return AlertDialog(
      title: const Text('Select another method'),
      contentPadding: const EdgeInsets.fromLTRB(0, 12, 0, 0),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final m in _otherMethods)
            ListTile(
              leading: Icon(_methodInfo(m).$3),
              title: Text(_methodInfo(m).$1),
              subtitle: Text(_methodInfo(m).$2),
              onTap: () => _switchTo(m),
            ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => setState(() => _choosing = false),
          child: const Text('Back'),
        ),
      ],
    );
  }
}
