import '../services/ble/plaud_credentials.dart';
import 'format.dart';

/// "85% · charging" or "85% · 2 h ago": the cached battery reading of a
/// recorder. A charging reading that is more than 10 minutes old also says
/// how old it is, since the recorder may have been unplugged since.
String plaudBatteryLabel(PlaudBatteryReading r, {DateTime? now}) {
  now ??= DateTime.now();
  final stale = now.difference(r.readAt) > const Duration(minutes: 10);
  if (r.charging == true) {
    return '${r.level}% · charging${stale ? ' · ${formatAgo(r.readAt, now: now)}' : ''}';
  }
  return '${r.level}% · ${formatAgo(r.readAt, now: now)}';
}

/// "Synced 2 h ago".
String plaudLastSyncLabel(DateTime at, {DateTime? now}) =>
    'Synced ${formatAgo(at, now: now)}';

/// The second line of a device card: the model and serial, or just the serial
/// when the recorder's name already is the model (so it is not said twice).
String plaudModelLine(
    {required String name, required String model, required String serial}) {
  String norm(String s) => s.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
  return norm(name) == norm(model) ? serial : '$model · $serial';
}

/// The recorder model, from the first three digits of its serial.
String plaudModelLabel(String serial) {
  switch (serial.length >= 3 ? serial.substring(0, 3) : '') {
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

/// "85%" for the library header chip; null when the recorder was never read.
/// (Charging is shown by the chip with a bolt icon, not in this text.)
String? plaudBatteryShort(PlaudBatteryReading? r) =>
    r == null ? null : '${r.level}%';

/// Which recorder the library header chip stands for: the one syncing now,
/// else the one the user picked, else the one synced last, else the first.
/// Null when there are no recorders.
PlaudDeviceCred? choosePlaudHeaderRecorder(List<PlaudDeviceCred> recorders,
    {String? syncingSerial, String? pickedSerial}) {
  if (recorders.isEmpty) return null;
  for (final serial in [syncingSerial, pickedSerial]) {
    if (serial == null) continue;
    for (final d in recorders) {
      if (d.serial == serial) return d;
    }
  }
  PlaudDeviceCred best = recorders.first;
  for (final d in recorders) {
    final t = d.lastSyncAt;
    if (t != null && (best.lastSyncAt == null || t.isAfter(best.lastSyncAt!))) {
      best = d;
    }
  }
  return best;
}

/// "Today at 08:36 · 2 h ago", or "Never" for a recorder not synced here yet.
String plaudLastSyncDetail(DateTime? at, {DateTime? now}) {
  if (at == null) return 'Never';
  return '${formatRelativeDate(at.toLocal(), now: now)} · '
      '${formatAgo(at, now: now)}';
}
