import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:provider/provider.dart';

import '../services/ble/plaud_credentials.dart';
import '../services/ble/plaud_device.dart';
import '../services/ble/plaud_import.dart';
import '../services/ble/plaud_sync_controller.dart';
import '../settings/settings.dart';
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
  Future<bool> _ensurePermissions(bool fast) async {
    final res = await [
      Permission.bluetoothScan,
      Permission.bluetoothConnect,
      Permission.locationWhenInUse,
      if (fast) Permission.nearbyWifiDevices,
    ].request();
    // On Android 12+ the bluetooth* perms matter; on older, location does.
    return res[Permission.bluetoothScan]?.isGranted != false &&
        res[Permission.bluetoothConnect]?.isGranted != false &&
        (res[Permission.locationWhenInUse]?.isGranted ??
            true); // granted or not-applicable
  }

  /// The sync itself lives in [PlaudSyncController] so it carries on, with
  /// the progress chip, if this screen is closed, and so a sync started by
  /// auto-sync shows up here too.
  Future<void> _sync(PlaudAccount cred, PlaudDeviceCred dev) async {
    final controller = context.read<PlaudSyncController>();
    final fast = context.read<Settings>().plaudFastTransfer;
    if (!await _ensurePermissions(fast)) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Bluetooth/Location permission is required')));
      return;
    }
    await controller.sync(cred, dev, fast: fast);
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
    final controller = context.watch<PlaudSyncController>();
    final settings = context.watch<Settings>();
    return AnimatedBuilder(
      animation: controller.session,
      builder: (context, _) {
        final session = controller.session;
        // The session is shared: show its state only for the recorder it ran
        // for, and keep the button off while another recorder is syncing.
        final mine = controller.device?.serial == dev.serial;
        final running = controller.syncing && mine;
        final otherBusy = controller.busy && !mine;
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
              value: settings.plaudFastTransfer,
              onChanged: controller.busy
                  ? null
                  : (v) {
                      settings.plaudFastTransfer = v;
                      settings.save();
                    },
            ),
            const SizedBox(height: 8),
            if (running)
              OutlinedButton.icon(
                onPressed: session.cancelRequested ? null : controller.cancel,
                icon: const Icon(Icons.close),
                label: Text(session.cancelRequested ? 'Cancelling…' : 'Cancel'),
              )
            else
              FilledButton.icon(
                onPressed:
                    controller.busy ? null : () => _sync(account, dev),
                icon: const Icon(Icons.bluetooth_searching),
                label: Text(otherBusy
                    ? 'Another recorder is syncing'
                    : controller.busy
                        ? 'Checking battery…'
                        : 'Connect & sync'),
              ),
            const SizedBox(height: 16),
            Row(children: [
              Text(_statusLabel(session.status),
                  style: const TextStyle(fontWeight: FontWeight.w700)),
              const SizedBox(width: 8),
              Expanded(child: Text(plaudSessionMessage(session),
                  style: TextStyle(color: context.colors.muted))),
            ]),
            if (session.wifiCloseNotice != null && !session.closingWifi)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(Icons.wifi_off,
                          size: 18, color: context.colors.danger),
                      const SizedBox(width: 8),
                      Expanded(
                          child: Text(session.wifiCloseNotice!,
                              style: const TextStyle(fontSize: 13))),
                    ]),
              ),
            if (running &&
                session.status == PlaudStatus.syncing &&
                !session.closingWifi &&
                session.fileIndex > 0) ...[
              const SizedBox(height: 8),
              Text(_fileLabel(session), style: const TextStyle(fontSize: 13)),
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                // A null value shows the indeterminate animation (size unknown).
                child: LinearProgressIndicator(value: session.progress),
              ),
            ],
            if (session.savedCount > 0)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                    'Saved ${session.savedCount} recording(s) to the library.'),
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
                session.log.isEmpty ? '—' : session.log.join('\n'),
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
  String _fileLabel(PlaudDeviceSession s) {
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
