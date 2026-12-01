import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';

import '../services/ble/plaud_credentials.dart';
import '../services/ble/plaud_device.dart';
import '../services/ble/plaud_import.dart';
import '../services/ble/plaud_sync_controller.dart';
import '../settings/settings.dart';
import 'plaud_device_text.dart';
import 'plaud_errors.dart';
import 'plaud_sync_actions.dart';
import 'theme.dart';

/// One recorder: what is known about it (battery, last sync, serial,
/// account), a Sync button with live progress, and the actions that belong to
/// it. Only what the recorder has actually reported is shown: it does not
/// report firmware or storage over Bluetooth in a form that is decoded, and
/// there is no dependable recording-time-per-percent figure.
///
/// The sync itself lives in [PlaudSyncController], so it carries on, with the
/// progress chip, if this screen is closed, and a sync started by the library
/// chip or by auto-sync shows up here too.
class PlaudDeviceScreen extends StatefulWidget {
  final String serial;
  const PlaudDeviceScreen({super.key, required this.serial});

  @override
  State<PlaudDeviceScreen> createState() => _PlaudDeviceScreenState();
}

class _PlaudDeviceScreenState extends State<PlaudDeviceScreen> {
  bool _closingWifi = false;

  Future<void> _turnOffWifi(PlaudAccount account, PlaudDeviceCred dev) async {
    final store = context.read<PlaudCredentials>();
    final messenger = ScaffoldMessenger.of(context);
    if (!await ensurePlaudPermissions(fast: false)) {
      messenger.showSnackBar(const SnackBar(
          content: Text('Bluetooth/Location permission is required')));
      return;
    }
    if (!mounted) return;
    setState(() => _closingWifi = true);
    final session = PlaudDeviceSession()
      ..onWifiClosePending = store.setWifiClosePending;
    var ok = false;
    try {
      ok = await session.turnOffWifi(account, dev);
    } finally {
      session.dispose();
      if (mounted) setState(() => _closingWifi = false);
    }
    messenger.showSnackBar(SnackBar(
        content: Text(ok
            ? "The recorder's WiFi is off."
            : "Couldn't reach the recorder. While its WiFi is on it can't be "
                'reached; it switches off by itself after about two minutes. '
                'Try again then.')));
  }

  @override
  Widget build(BuildContext context) {
    final cred = context.watch<PlaudCredentials>();
    final dev = cred.deviceBySerial(widget.serial);
    final account = dev == null ? null : cred.accountFor(dev.serial);
    return Scaffold(
      appBar: AppBar(title: Text(dev?.name ?? 'Plaud device')),
      body: dev == null || account == null
          ? Center(
              child: Text('No paired device.',
                  style: TextStyle(color: context.colors.muted)))
          : _body(context, account, dev),
    );
  }

  Widget _body(BuildContext context, PlaudAccount account, PlaudDeviceCred dev) {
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
        final muted = TextStyle(color: context.colors.muted);
        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: CircleAvatar(
                radius: 24,
                backgroundColor: context.colors.fill,
                foregroundColor: context.colors.text,
                child: const Icon(Icons.headphones_outlined),
              ),
              title: Text(dev.name,
                  style: const TextStyle(
                      fontSize: 18, fontWeight: FontWeight.w600)),
              subtitle: Text(plaudModelLine(
                  name: dev.name,
                  model: plaudModelLabel(dev.serial),
                  serial: dev.serial)),
            ),
            const SizedBox(height: 4),
            _info(context, 'Battery', _batteryText(dev.battery),
                valueColor:
                    _batteryLow(dev.battery) ? context.colors.danger : null),
            _info(context, 'Last sync', plaudLastSyncDetail(dev.lastSyncAt)),
            _info(context, 'Serial', dev.serial),
            _info(context, 'Account', account.fullLabel),
            const SizedBox(height: 16),
            if (running)
              OutlinedButton.icon(
                onPressed: session.cancelRequested ? null : controller.cancel,
                icon: const Icon(Icons.close),
                label: Text(session.cancelRequested ? 'Cancelling…' : 'Cancel'),
              )
            else
              FilledButton.icon(
                onPressed: controller.busy
                    ? null
                    : () => startPlaudSync(context, dev),
                icon: const Icon(Icons.bluetooth_searching),
                label: Text(otherBusy
                    ? 'Another recorder is syncing'
                    : controller.busy
                        ? 'Checking battery…'
                        : 'Sync'),
              ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              onPressed: controller.busy || _closingWifi
                  ? null
                  : () => _turnOffWifi(account, dev),
              icon: _closingWifi
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.wifi_off),
              label: Text(_closingWifi ? 'Turning off…' : 'Turn off WiFi'),
            ),
            if (dev.wifiClosePending)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                    "The recorder's WiFi may still be on after a transfer.",
                    style: muted.copyWith(fontSize: 13)),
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
            if (mine) ...[
              const SizedBox(height: 8),
              Row(children: [
                Text(_statusLabel(session.status),
                    style: const TextStyle(fontWeight: FontWeight.w700)),
                const SizedBox(width: 8),
                Expanded(
                    child: Text(plaudSessionMessage(session), style: muted)),
              ]),
            ],
            if (mine &&
                session.wifiCloseNotice != null &&
                !session.closingWifi)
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
            if (mine && session.savedCount > 0)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                    'Saved ${session.savedCount} recording(s) to the library.'),
              ),
            const SizedBox(height: 8),
            Theme(
              data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
              child: ExpansionTile(
                tilePadding: EdgeInsets.zero,
                childrenPadding: EdgeInsets.zero,
                title: const Text('Diagnostics',
                    style: TextStyle(fontWeight: FontWeight.w700)),
                children: [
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
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _info(BuildContext context, String label, String value,
      {Color? valueColor}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        SizedBox(
          width: 96,
          child: Text(label, style: TextStyle(color: context.colors.muted)),
        ),
        Expanded(
          child: Text(value,
              style: TextStyle(
                  fontWeight: FontWeight.w600,
                  color: valueColor ?? context.colors.text)),
        ),
      ]),
    );
  }

  bool _batteryLow(PlaudBatteryReading? b) =>
      b != null && b.level <= 15 && b.charging != true;

  /// "85% · charging" / "85% · 2 h ago", or "Not read yet".
  String _batteryText(PlaudBatteryReading? b) =>
      b == null ? 'Not read yet' : plaudBatteryLabel(b);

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
