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
