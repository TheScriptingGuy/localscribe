import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_reactive_ble/flutter_reactive_ble.dart';
import 'package:permission_handler/permission_handler.dart';

import '../../settings/settings.dart';
import '../../ui/plaud_errors.dart';
import '../audio/recording_service.dart';
import '../library/recording_store.dart';
import 'plaud_credentials.dart';
import 'plaud_crypto.dart';
import 'plaud_device.dart';
import 'plaud_import.dart';

/// Least time between two automatic sync attempts.
const plaudAutoSyncMinGap = Duration(minutes: 5);

/// Whether an automatic sync may start now. Pure, so the guards are testable:
/// the switch must be on, nothing else may be syncing or recording, and the
/// last attempt must be at least [plaudAutoSyncMinGap] ago.
bool plaudAutoSyncAllowed({
  required bool enabled,
  required bool syncing,
  required bool recording,
  required DateTime? lastAttempt,
  required DateTime now,
}) {
  if (!enabled || syncing || recording) return false;
  if (lastAttempt != null && now.difference(lastAttempt) < plaudAutoSyncMinGap) {
    return false;
  }
  return true;
}

/// The warning to show after a sync, or null when the battery is fine. Nothing
/// is shown when the warning is off ([thresholdPercent] 0), while the recorder
/// is charging, or above the threshold. There is no reliable hours-per-percent
/// figure for the recorders, so no time estimate is given.
String? plaudLowBatteryNotice(int level, bool? charging, int thresholdPercent,
    {String label = 'Recorder'}) {
  if (thresholdPercent <= 0 || charging == true) return null;
  if (level > thresholdPercent) return null;
  return '$label at $level% — charge it soon';
}

/// The one-line progress text for the chip while [s] is syncing.
String plaudSyncChipText(PlaudDeviceSession s, {bool checkingBattery = false}) {
  if (checkingBattery) return 'Checking battery…';
  if (s.status == PlaudStatus.syncing && s.fileIndex > 0) {
    final p = s.progress;
    return 'Syncing ${s.fileIndex} of ${s.fileCount}'
        '${p == null ? '' : ' · ${(p * 100).floor()}%'}';
  }
  return switch (s.status) {
    PlaudStatus.scanning => 'Looking for the recorder…',
    PlaudStatus.connecting || PlaudStatus.handshaking => 'Connecting…',
    _ => 'Syncing…',
  };
}

/// The few characters of progress the library header chip has room for:
/// "3/12" while files transfer, "…" before that, "Battery" for the check
/// after a sync.
String plaudSyncChipShort(
    {required PlaudStatus status,
    required int fileIndex,
    required int fileCount,
    bool checkingBattery = false}) {
  if (checkingBattery) return 'Battery';
  if (status == PlaudStatus.syncing && fileIndex > 0) {
    return '$fileIndex/$fileCount';
  }
  return '…';
}

/// Runs the recorder sync for the whole app, so the sync screen, the
/// auto-sync on open and the progress chip all show the same session. Every
/// sync goes through [sync], so the library dedupe, the WiFi close/retry
/// logic and the low-battery notice apply to manual and automatic runs alike.
class PlaudSyncController extends ChangeNotifier {
  final PlaudCredentials credentials;
  final RecordingStore store;
  final Settings settings;
  final DateTime Function() _now;

  PlaudSyncController({
    required this.credentials,
    required this.store,
    required this.settings,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final PlaudDeviceSession session = PlaudDeviceSession();
  final FlutterReactiveBle _ble = FlutterReactiveBle();

  final _notices = StreamController<String>.broadcast();

  /// Short messages for a snackbar: the low-battery warning, or why an
  /// automatic sync failed.
  Stream<String> get notices => _notices.stream;

  bool _syncing = false;
  bool _checkingBattery = false;
  bool _autoScanning = false;
  bool _auto = false;
  bool _disposed = false;
  DateTime? _lastAuto;
  PlaudDeviceCred? _device;

  /// True while a recording is being transferred.
  bool get syncing => _syncing;

  /// True while the sync, or the battery read after it, owns Bluetooth.
  bool get busy => _syncing || _checkingBattery;

  bool get checkingBattery => _checkingBattery;

  /// True when the current (or last) run was started by auto-sync.
  bool get auto => _auto;

  /// The recorder of the current (or last) run.
  PlaudDeviceCred? get device => _device;

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  void cancel() => session.cancel();

  /// Syncs [dev] now. Saves each recording as it arrives, remembers the sync,
  /// then checks the battery for the low-battery notice.
  Future<void> sync(PlaudAccount account, PlaudDeviceCred dev,
      {required bool fast, bool auto = false}) async {
    if (busy) return;
    _syncing = true;
    _auto = auto;
    _device = dev;
    _changed();
    try {
      final have = store.deviceFileIdsFor(dev.serial);
      session.onWifiClosePending = credentials.setWifiClosePending;
      final pem = account.rsaPrivateKeyPem;
      final priv = (pem == null || pem.isEmpty)
          ? null
          : PlaudCrypto.privateKeyFromPem(pem);
      // Each file is saved the moment it has fully arrived: unmask the Opus,
      // wrap it in Ogg so the normal decode -> transcribe path works, and
      // keep the recorder's highlight marks. A dropped connection or a Cancel
      // then keeps what is already in the library.
      await session.sync(account, dev, skip: have, fast: fast,
          onFile: (d) async {
        if (store.deviceFileIdsFor(dev.serial).contains(d.fileId)) return;
        await addPlaudRecording(store, priv, d,
            serial: dev.serial, accountId: account.userId);
      });
      final saved = session.savedCount > 0;
      // A finished sync, or a cancelled/failed one that still saved files,
      // counts.
      if (session.status == PlaudStatus.done || saved) {
        await credentials.recordSync(dev.serial, _now());
      }
      if (auto && session.status == PlaudStatus.error) {
        final err = session.lastError;
        _notices.add('Auto-sync: ${err == null ? session.message : describePlaudError(err)}');
      }
      _syncing = false;
      if (session.status == PlaudStatus.done || saved) {
        await _lowBatteryCheck(account, dev);
      }
    } finally {
      _syncing = false;
      _checkingBattery = false;
      _changed();
    }
  }

  /// Reads the battery once more after a sync and warns when it is low. Falls
  /// back to a reading made in the last half hour when the recorder can't be
  /// reached again. Never throws.
  Future<void> _lowBatteryCheck(
      PlaudAccount account, PlaudDeviceCred dev) async {
    final threshold = settings.plaudLowBatteryPercent;
    if (threshold <= 0 || _disposed) return;
    _checkingBattery = true;
    _changed();
    final s = PlaudDeviceSession()
      ..onWifiClosePending = credentials.setWifiClosePending;
    int? level;
    bool? charging;
    try {
      final b = await s
          .readBattery(dev, account: account)
          .timeout(const Duration(seconds: 25), onTimeout: () => null);
      if (b != null) {
        level = b.level;
        charging = b.charging;
        await credentials.recordBattery(
            dev.serial,
            PlaudBatteryReading(
                level: b.level, charging: b.charging, readAt: _now()));
      }
    } catch (e) {
      debugPrint('Plaud battery check failed: $e');
    } finally {
      s.dispose();
    }
    if (level == null) {
      final cached = credentials.deviceBySerial(dev.serial)?.battery;
      if (cached != null &&
          _now().difference(cached.readAt) < const Duration(minutes: 30)) {
        level = cached.level;
        charging = cached.charging;
      }
    }
    if (level == null) return;
    final many = credentials.accounts.fold<int>(0, (n, a) => n + a.devices.length) > 1;
    final text = plaudLowBatteryNotice(level, charging, threshold,
        label: many ? dev.name : 'Recorder');
    if (text != null) _notices.add(text);
  }

  /// Called when the app opens or comes back to the foreground. If auto-sync
  /// is on and a paired recorder is advertising, syncs it. Skips silently
  /// when Bluetooth is off, permissions are missing, or something else is
  /// running; at most one attempt every [plaudAutoSyncMinGap].
  Future<void> autoSyncOnOpen() async {
    final now = _now();
    if (_disposed ||
        _autoScanning ||
        !plaudAutoSyncAllowed(
          enabled: settings.plaudAutoSync,
          syncing: busy,
          recording: RecordingService.isRecording ||
              RecordingService.hasWork(RecordingService.deviceRecordingOwner),
          lastAttempt: _lastAuto,
          now: now,
        )) {
      return;
    }
    final targets = <(PlaudAccount, PlaudDeviceCred)>[
      for (final a in credentials.accounts)
        if (a.rsaPrivateKeyPem?.isNotEmpty ?? false)
          for (final d in a.devices)
            if (_isPaired(d)) (a, d),
    ];
    if (targets.isEmpty) return;
    _lastAuto = now;
    _autoScanning = true;
    try {
      if (!await _canScanQuietly()) return;
      final serial = await _scanForPaired(
          {for (final t in targets) t.$2.serial}, const Duration(seconds: 5));
      if (serial == null || _disposed || busy) return;
      final hit = targets.firstWhere((t) => t.$2.serial == serial);
      final fast = settings.plaudFastTransfer &&
          (await Permission.nearbyWifiDevices.status).isGranted;
      _autoScanning = false;
      await sync(hit.$1, hit.$2, fast: fast, auto: true);
    } catch (e) {
      debugPrint('Plaud auto-sync failed: $e');
      _notices.add("Auto-sync didn't work. Try syncing by hand.");
    } finally {
      _autoScanning = false;
    }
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

  /// Scans up to [timeout] and returns the first of [serials] that is
  /// advertising, or null.
  Future<String?> _scanForPaired(Set<String> serials, Duration timeout) async {
    final found = Completer<String?>();
    final sub = _ble
        .scanForDevices(withServices: const [], scanMode: ScanMode.lowLatency)
        .listen((d) {
      final serial = plaudAdvertSerial(d.manufacturerData);
      if (serial != null &&
          serials.contains(serial) &&
          !found.isCompleted) {
        found.complete(serial);
      }
    }, onError: (_) {
      if (!found.isCompleted) found.complete(null);
    });
    try {
      return await found.future.timeout(timeout, onTimeout: () => null);
    } finally {
      await sub.cancel();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _notices.close();
    session.dispose();
    super.dispose();
  }
}
