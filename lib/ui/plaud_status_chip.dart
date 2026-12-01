import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../services/ble/plaud_credentials.dart';
import '../services/ble/plaud_sync_controller.dart';
import 'plaud_device_screen.dart';
import 'plaud_device_text.dart';
import 'plaud_recorder_picker.dart';
import 'plaud_sync_actions.dart';
import 'theme.dart';

/// Small chip in the library header: the recorder's name, its last known
/// battery and, while a sync runs, a spinner with the progress. Tap syncs the
/// recorder (or, while a sync runs, opens its page); long press opens its
/// page; with two or more recorders the arrow picks which one the chip is for.
/// Not shown without a paired recorder.
class PlaudStatusChip extends StatefulWidget {
  const PlaudStatusChip({super.key});

  @override
  State<PlaudStatusChip> createState() => _PlaudStatusChipState();
}

class _PlaudStatusChipState extends State<PlaudStatusChip> {
  String? _picked;

  void _openDevice(PlaudDeviceCred d) => Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => PlaudDeviceScreen(serial: d.serial)));

  Future<void> _pick(List<PlaudDeviceCred> recorders) async {
    final d = await pickPlaudRecorder(context, recorders);
    if (d != null && mounted) setState(() => _picked = d.serial);
  }

  @override
  Widget build(BuildContext context) {
    final cred = context.watch<PlaudCredentials>();
    final sync = context.watch<PlaudSyncController>();
    final recorders = <PlaudDeviceCred>[
      for (final a in cred.accounts)
        if (a.isConfigured)
          for (final d in a.devices)
            if (d.isPaired) d,
    ];
    final dev = choosePlaudHeaderRecorder(recorders,
        syncingSerial: sync.busy ? sync.device?.serial : null,
        pickedSerial: _picked);
    if (dev == null) return const SizedBox.shrink();
    final colors = context.colors;
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: AnimatedBuilder(
        animation: sync.session,
        builder: (context, _) {
          final busy = sync.busy && sync.device?.serial == dev.serial;
          final battery = plaudBatteryShort(dev.battery);
          final low = dev.battery != null &&
              dev.battery!.level <= 15 &&
              dev.battery!.charging != true;
          final trailing = busy
              ? plaudSyncChipShort(
                  status: sync.session.status,
                  fileIndex: sync.session.fileIndex,
                  fileCount: sync.session.fileCount,
                  checkingBattery: sync.checkingBattery)
              : battery;
          final multi = recorders.length > 1;
          return Semantics(
            button: true,
            label: busy ? '${dev.name}, syncing' : 'Sync ${dev.name}',
            child: Material(
              color: colors.fill,
              shape: const StadiumBorder(),
              clipBehavior: Clip.antiAlias,
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                InkWell(
                  onTap: busy
                      ? () => _openDevice(dev)
                      : sync.busy
                          ? null
                          : () => startPlaudSync(context, dev, report: true),
                  onLongPress: () => _openDevice(dev),
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(10, 7, multi ? 2 : 10, 7),
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      if (busy) ...[
                        const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                        const SizedBox(width: 6),
                      ],
                      // Narrow, so the "LocalScribe" title keeps its room.
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 64),
                        child: Text(dev.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                fontSize: 12, fontWeight: FontWeight.w600)),
                      ),
                      if (trailing != null) ...[
                        const SizedBox(width: 5),
                        Text(trailing,
                            style: TextStyle(
                                fontSize: 12,
                                color: low ? colors.danger : colors.muted)),
                        if (!busy && dev.battery?.charging == true)
                          Icon(Icons.bolt, size: 13, color: colors.muted),
                      ],
                    ]),
                  ),
                ),
                if (multi)
                  InkWell(
                    onTap: busy ? null : () => _pick(recorders),
                    child: const Padding(
                      padding: EdgeInsets.fromLTRB(0, 7, 4, 7),
                      child: Icon(Icons.arrow_drop_down, size: 18),
                    ),
                  ),
              ]),
            ),
          );
        },
      ),
    );
  }
}
