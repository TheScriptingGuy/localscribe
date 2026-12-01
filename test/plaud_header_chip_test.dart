import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:localscribe/services/ble/plaud_credentials.dart';
import 'package:localscribe/services/ble/plaud_device.dart';
import 'package:localscribe/services/ble/plaud_sync_controller.dart';
import 'package:localscribe/ui/plaud_device_text.dart';

PlaudDeviceCred _dev(String serial, {DateTime? sync, bool key = true}) {
  final k = Uint8List(256);
  if (key) k[0] = 1;
  return PlaudDeviceCred(
      serial: serial, name: 'Note $serial', publicKey: k, lastSyncAt: sync);
}

void main() {
  group('choosePlaudHeaderRecorder', () {
    test('none without recorders', () {
      expect(choosePlaudHeaderRecorder(const []), isNull);
    });

    test('the one syncing wins, then the picked one', () {
      final a = _dev('A'), b = _dev('B'), c = _dev('C');
      final all = [a, b, c];
      expect(
          choosePlaudHeaderRecorder(all, syncingSerial: 'C', pickedSerial: 'B'),
          c);
      expect(choosePlaudHeaderRecorder(all, pickedSerial: 'B'), b);
      // A serial that is no longer paired is ignored.
      expect(choosePlaudHeaderRecorder(all, pickedSerial: 'Z'), a);
    });

    test('otherwise the most recently synced, else the first', () {
      final a = _dev('A', sync: DateTime(2026, 11, 1));
      final b = _dev('B', sync: DateTime(2026, 11, 20));
      final c = _dev('C');
      expect(choosePlaudHeaderRecorder([a, b, c]), b);
      expect(choosePlaudHeaderRecorder([c, a]), a);
      expect(choosePlaudHeaderRecorder([c, _dev('D')]), c);
    });
  });

  group('PlaudDeviceCred.isPaired', () {
    test('needs a non-empty 256-byte key', () {
      expect(_dev('A').isPaired, isTrue);
      expect(_dev('A', key: false).isPaired, isFalse);
      expect(
          PlaudDeviceCred(serial: 'A', name: 'n', publicKey: Uint8List(10))
              .isPaired,
          isFalse);
    });
  });

  group('chip and detail text', () {
    test('battery short form', () {
      expect(plaudBatteryShort(null), isNull);
      final t = DateTime(2026, 11, 1);
      expect(plaudBatteryShort(PlaudBatteryReading(level: 85, readAt: t)),
          '85%');
      expect(
          plaudBatteryShort(
              PlaudBatteryReading(level: 85, charging: true, readAt: t)),
          '85% +');
    });

    test('last sync detail', () {
      final now = DateTime(2026, 11, 30, 12, 0);
      expect(plaudLastSyncDetail(null), 'Never');
      expect(plaudLastSyncDetail(DateTime(2026, 11, 30, 10, 0), now: now),
          'Today at 10:00 · 2 h ago');
    });

    test('model from the serial prefix', () {
      expect(plaudModelLabel('881234'), 'Note Pro');
      expect(plaudModelLabel('882234'), 'NotePin S');
      expect(plaudModelLabel('880234'), 'NotePin');
      expect(plaudModelLabel('860234'), 'Plaud One');
      expect(plaudModelLabel('88B'), 'Plaud Note');
      expect(plaudModelLabel(''), 'Plaud Note');
    });

    test('short sync progress for the header chip', () {
      String short(PlaudStatus st, int i, int n, {bool battery = false}) =>
          plaudSyncChipShort(
              status: st, fileIndex: i, fileCount: n, checkingBattery: battery);
      expect(short(PlaudStatus.connecting, 0, 0), '…');
      expect(short(PlaudStatus.syncing, 0, 0), '…');
      expect(short(PlaudStatus.syncing, 3, 12), '3/12');
      expect(short(PlaudStatus.done, 3, 12, battery: true), 'Battery');
    });
  });
}
