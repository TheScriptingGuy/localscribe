import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:provider/provider.dart';

import '../services/ble/plaud_credentials.dart';
import '../services/ble/plaud_device.dart';
import '../services/ble/plaud_sync_controller.dart';
import '../settings/settings.dart';
import 'plaud_errors.dart';

/// Asks for the Bluetooth (and, for fast transfer, nearby WiFi) permissions a
/// sync needs. True when it can go ahead.
Future<bool> ensurePlaudPermissions({required bool fast}) async {
  final res = await [
    Permission.bluetoothScan,
    Permission.bluetoothConnect,
    Permission.locationWhenInUse,
    if (fast) Permission.nearbyWifiDevices,
  ].request();
  // On Android 12+ the bluetooth* perms matter; on older, location does.
  return res[Permission.bluetoothScan]?.isGranted != false &&
      res[Permission.bluetoothConnect]?.isGranted != false &&
      (res[Permission.locationWhenInUse]?.isGranted ?? true);
}

/// What a finished sync should say in a snackbar, or null when there is
/// nothing to add (cancelled).
String? plaudSyncResultText(PlaudDeviceSession s) {
  if (s.status == PlaudStatus.error) return plaudSessionMessage(s);
  if (s.savedCount > 0) return 'Saved ${s.savedCount} recording(s) to the library.';
  if (s.status == PlaudStatus.done) return 'Nothing new on the recorder.';
  return null;
}

/// Syncs [dev] through the app-wide [PlaudSyncController], so the progress
/// shows everywhere. With [report], the result goes to a snackbar (for a
/// start from the library header, where no sync screen shows it).
Future<void> startPlaudSync(BuildContext context, PlaudDeviceCred dev,
    {bool report = false}) async {
  final controller = context.read<PlaudSyncController>();
  final creds = context.read<PlaudCredentials>();
  final fast = context.read<Settings>().plaudFastTransfer;
  final messenger = ScaffoldMessenger.of(context);
  final account = creds.accountFor(dev.serial);
  if (account == null || controller.busy) return;
  if (!await ensurePlaudPermissions(fast: fast)) {
    messenger.showSnackBar(const SnackBar(
        content: Text('Bluetooth/Location permission is required')));
    return;
  }
  await controller.sync(account, dev, fast: fast);
  if (!report) return;
  final text = plaudSyncResultText(controller.session);
  if (text != null) {
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }
}
