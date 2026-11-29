import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:provider/provider.dart';

import '../services/ble/plaud_credentials.dart';
import '../services/ble/plaud_crypto.dart';
import '../services/ble/plaud_device.dart';
import '../services/ble/plaud_import.dart';
import '../services/library/recording_store.dart';
import 'plaud_devices_screen.dart';
import 'plaud_errors.dart';
import 'theme.dart';

/// Import recordings straight from the user's Plaud recorder over BLE — no
/// Plaud app, no Plaud servers. Optionally target a specific [serial]; when
/// omitted the first paired device is used.
class PlaudImportScreen extends StatefulWidget {
  final String? serial;
  const PlaudImportScreen({super.key, this.serial});

  @override
  State<PlaudImportScreen> createState() => _PlaudImportScreenState();
}

class _PlaudImportScreenState extends State<PlaudImportScreen> {
  final _session = PlaudDeviceSession();
  bool _running = false;
  bool _fast = true;

  @override
  void dispose() {
    // Mid-sync this cancels and lets the session close the recorder's link
    // before it disposes itself; recordings already saved stay in the library.
    _session.dispose();
    super.dispose();
  }

  Future<bool> _ensurePermissions() async {
    final res = await [
      Permission.bluetoothScan,
      Permission.bluetoothConnect,
      Permission.locationWhenInUse,
      if (_fast) Permission.nearbyWifiDevices,
    ].request();
    // On Android 12+ the bluetooth* perms matter; on older, location does.
    return res[Permission.bluetoothScan]?.isGranted != false &&
        res[Permission.bluetoothConnect]?.isGranted != false &&
        (res[Permission.locationWhenInUse]?.isGranted ??
            true); // granted or not-applicable
  }

  Future<void> _sync(PlaudAccount cred, PlaudDeviceCred dev) async {
    if (!await _ensurePermissions()) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Bluetooth/Location permission is required')));
      return;
    }
    setState(() => _running = true);
    final store = context.read<RecordingStore>();
    final credentials = context.read<PlaudCredentials>();
    final have = store.deviceFileIdsFor(dev.serial);
    _session.onWifiClosePending = credentials.setWifiClosePending;
    final pem = cred.rsaPrivateKeyPem;
    final priv = (pem == null || pem.isEmpty)
        ? null
        : PlaudCrypto.privateKeyFromPem(pem);
    // Each file is saved the moment it has fully arrived: unmask the Opus,
    // wrap it in Ogg so the normal decode -> transcribe path works, and keep
    // the recorder's highlight marks. A dropped connection or a Cancel then
    // keeps what is already in the library.
    await _session.sync(cred, dev, skip: have, fast: _fast, onFile: (d) async {
      if (store.deviceFileIdsFor(dev.serial).contains(d.fileId)) return;
      await addPlaudRecording(store, priv, d,
          serial: dev.serial, accountId: cred.userId);
    });
    // Remember the sync even if this screen was left meanwhile: a finished
    // sync, or a cancelled/failed one that still saved files, counts.
    if (_session.status == PlaudStatus.done || _session.savedCount > 0) {
      await credentials.recordSync(dev.serial, DateTime.now());
    }
    if (!mounted) return;
    setState(() => _running = false);
  }

  @override
  Widget build(BuildContext context) {
    final cred = context.watch<PlaudCredentials>();
    return Scaffold(
      appBar: AppBar(
        title: const Text('Plaud device'),
        actions: [
          IconButton(
            icon: const Icon(Icons.devices_outlined),
            tooltip: 'Devices',
            onPressed: () => Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => const PlaudDevicesScreen())),
          ),
        ],
      ),
      body: !cred.isConfigured
          ? _needsCredentials(context)
          : _syncBody(context, cred),
    );
  }

  Widget _needsCredentials(BuildContext context) => Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Icon(Icons.cloud_off_outlined,
                size: 48, color: context.colors.muted),
            const SizedBox(height: 16),
            Text(
              'Sign in to Plaud first to connect to your recorder.',
              textAlign: TextAlign.center,
              style: TextStyle(color: context.colors.muted),
            ),
            const SizedBox(height: 16),
            FilledButton(
              onPressed: () => Navigator.of(context).push(MaterialPageRoute(
                  builder: (_) => const PlaudDevicesScreen())),
              child: const Text('Sign in to Plaud'),
            ),
          ]),
        ),
      );

  Widget _syncBody(BuildContext context, PlaudCredentials cred) {
    final dev = (widget.serial != null
            ? cred.deviceBySerial(widget.serial!)
            : null) ??
        (cred.devices.isNotEmpty ? cred.devices.first : null);
    final account = dev == null ? null : cred.accountFor(dev.serial);
    if (dev == null || account == null) {
      return Center(
          child: Text('No paired device.',
              style: TextStyle(color: context.colors.muted)));
    }
    return AnimatedBuilder(
      animation: _session,
      builder: (context, _) {
        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.memory),
              title: Text(dev.name),
              subtitle: Text(cred.accounts.length > 1
                  ? 'serial ${dev.serial} · ${account.fullLabel}'
                  : 'serial ${dev.serial}'),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Fast transfer over WiFi'),
              subtitle: const Text('The recorder opens its own WiFi network; '
                  'the phone joins it for the download. Falls back to '
                  'Bluetooth if that fails.'),
              value: _fast,
              onChanged: _running ? null : (v) => setState(() => _fast = v),
            ),
            const SizedBox(height: 8),
            if (_running)
              OutlinedButton.icon(
                onPressed:
                    _session.cancelRequested ? null : _session.cancel,
                icon: const Icon(Icons.close),
                label:
                    Text(_session.cancelRequested ? 'Cancelling…' : 'Cancel'),
              )
            else
              FilledButton.icon(
                onPressed: () => _sync(account, dev),
                icon: const Icon(Icons.bluetooth_searching),
                label: const Text('Connect & sync'),
              ),
            const SizedBox(height: 16),
            Row(children: [
              Text(_statusLabel(_session.status),
                  style: const TextStyle(fontWeight: FontWeight.w700)),
              const SizedBox(width: 8),
              Expanded(child: Text(plaudSessionMessage(_session),
                  style: TextStyle(color: context.colors.muted))),
            ]),
            if (_session.wifiCloseNotice != null && !_session.closingWifi)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(Icons.wifi_off,
                          size: 18, color: context.colors.danger),
                      const SizedBox(width: 8),
                      Expanded(
                          child: Text(_session.wifiCloseNotice!,
                              style: const TextStyle(fontSize: 13))),
                    ]),
              ),
            if (_running &&
                _session.status == PlaudStatus.syncing &&
                !_session.closingWifi &&
                _session.fileIndex > 0) ...[
              const SizedBox(height: 8),
              Text(_fileLabel(), style: const TextStyle(fontSize: 13)),
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                // A null value shows the indeterminate animation (size unknown).
                child: LinearProgressIndicator(value: _session.progress),
              ),
            ],
            if (_session.savedCount > 0)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                    'Saved ${_session.savedCount} recording(s) to the library.'),
              ),
            const SizedBox(height: 16),
            const Text('Log', style: TextStyle(fontWeight: FontWeight.w700)),
            const SizedBox(height: 4),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: context.colors.fill,
                borderRadius: BorderRadius.circular(8),
              ),
              child: SelectableText(
                _session.log.isEmpty ? '—' : _session.log.join('\n'),
                style: const TextStyle(
                    fontFamily: 'monospace', fontSize: 11, height: 1.4),
              ),
            ),
          ],
        );
      },
    );
  }

  /// "Recording 2 of 5 · 2026-11-28 08:59 · 43%"
  String _fileLabel() {
    final s = _session;
    final id = s.currentFileId;
    final t = id == null ? null : fileIdTime(id);
    final p = s.progress;
    return [
      'Recording ${s.fileIndex} of ${s.fileCount}',
      if (t != null) DateFormat('yyyy-MM-dd HH:mm').format(t),
      if (p != null) '${(p * 100).floor()}%',
    ].join(' · ');
  }

  String _statusLabel(PlaudStatus s) => switch (s) {
        PlaudStatus.idle => 'Ready',
        PlaudStatus.scanning => 'Scanning',
        PlaudStatus.connecting => 'Connecting',
        PlaudStatus.handshaking => 'Handshake',
        PlaudStatus.syncing => 'Syncing',
        PlaudStatus.recording => 'Recording',
        PlaudStatus.stopping => 'Stopping',
        PlaudStatus.done => 'Done',
        PlaudStatus.error => 'Error',
      };
}
