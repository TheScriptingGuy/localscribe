import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:localscribe/services/ble/plaud_credentials.dart';
import 'package:localscribe/services/ble/plaud_device.dart';
import 'package:localscribe/ui/format.dart';
import 'package:localscribe/ui/plaud_device_text.dart';

void main() {
  group('parsePlaudBattery (op 0x09 reply content)', () {
    test('reads charging then level, as captured: 01 09 00 | 01 64', () {
      final b = parsePlaudBattery([0x01, 0x64])!;
      expect(b.level, 100);
      expect(b.charging, isTrue);
    });

    test('charging flag 0 means not charging', () {
      final b = parsePlaudBattery([0x00, 0x55])!;
      expect(b.level, 85);
      expect(b.charging, isFalse);
    });

    test('too short or an impossible level is no reading', () {
      expect(parsePlaudBattery(const []), isNull);
      expect(parsePlaudBattery([0x01]), isNull);
      expect(parsePlaudBattery([0x00, 0xff]), isNull);
    });
  });

  group('device cache in the credentials file', () {
    PlaudDeviceCred cred({PlaudBatteryReading? b, DateTime? sync}) =>
        PlaudDeviceCred(
            serial: 'S1',
            name: 'PLAUD NOTE',
            publicKey: Uint8List(256),
            battery: b,
            lastSyncAt: sync);

    test('battery and last sync round-trip through JSON', () {
      final readAt = DateTime.utc(2026, 11, 29, 10, 30);
      final sync = DateTime.utc(2026, 11, 28, 8, 0);
      final back = PlaudDeviceCred.fromJson(
          cred(b: PlaudBatteryReading(level: 85, charging: true, readAt: readAt),
                  sync: sync)
              .toJson());
      expect(back.battery!.level, 85);
      expect(back.battery!.charging, isTrue);
      expect(back.battery!.readAt.toUtc(), readAt);
      expect(back.lastSyncAt!.toUtc(), sync);
    });

    test('an unknown charging state stays unknown', () {
      final back = PlaudDeviceCred.fromJson(cred(
              b: PlaudBatteryReading(
                  level: 40, readAt: DateTime.utc(2026, 11, 29)))
          .toJson());
      expect(back.battery!.charging, isNull);
    });

    test('old files without the fields load as null', () {
      final back = PlaudDeviceCred.fromJson({
        'serial': 'S1',
        'name': 'Note',
        'publicKeyHex': '00' * 256,
      });
      expect(back.battery, isNull);
      expect(back.lastSyncAt, isNull);
      final json = back.toJson();
      expect(json.containsKey('battery'), isFalse);
      expect(json.containsKey('lastSyncAt'), isFalse);
    });

    test('a damaged battery entry is ignored', () {
      for (final junk in <Object?>[
        'x',
        42,
        {'level': 'high', 'readAt': '2026-11-29T10:00:00Z'},
        {'level': 50},
        {'level': 50, 'readAt': 'yesterday'},
      ]) {
        final back = PlaudDeviceCred.fromJson({
          'serial': 'S1',
          'publicKeyHex': '',
          'battery': junk,
        });
        expect(back.battery, isNull, reason: '$junk');
      }
    });
  });

  group('card text', () {
    final now = DateTime(2026, 11, 29, 12, 0);

    test('formatAgo', () {
      expect(formatAgo(now, now: now), 'just now');
      expect(formatAgo(now.subtract(const Duration(minutes: 5)), now: now),
          '5 min ago');
      expect(formatAgo(now.subtract(const Duration(hours: 2, minutes: 10)),
          now: now), '2 h ago');
      expect(formatAgo(now.subtract(const Duration(days: 3)), now: now),
          '3 d ago');
      // A clock that moved back is not a negative age.
      expect(formatAgo(now.add(const Duration(minutes: 3)), now: now),
          'just now');
    });

    test('battery label: charging, or age', () {
      expect(
          plaudBatteryLabel(
              PlaudBatteryReading(level: 85, charging: true, readAt: now),
              now: now),
          '85% · charging');
      expect(
          plaudBatteryLabel(
              PlaudBatteryReading(
                  level: 85,
                  charging: false,
                  readAt: now.subtract(const Duration(hours: 2))),
              now: now),
          '85% · 2 h ago');
      expect(
          plaudBatteryLabel(
              PlaudBatteryReading(
                  level: 70, readAt: now.subtract(const Duration(minutes: 3))),
              now: now),
          '70% · 3 min ago');
    });

    test('an old charging reading also says how old it is', () {
      expect(
          plaudBatteryLabel(
              PlaudBatteryReading(
                  level: 60,
                  charging: true,
                  readAt: now.subtract(const Duration(hours: 1))),
              now: now),
          '60% · charging · 1 h ago');
    });

    test('last sync label', () {
      expect(
          plaudLastSyncLabel(now.subtract(const Duration(hours: 5)), now: now),
          'Synced 5 h ago');
    });

    test('the model is not repeated when the name is the model', () {
      expect(
          plaudModelLine(name: 'Plaud Note', model: 'Plaud Note', serial: 'S1'),
          'S1');
      expect(
          plaudModelLine(name: 'PLAUD_NOTE', model: 'Plaud Note', serial: 'S1'),
          'S1');
      expect(
          plaudModelLine(name: 'Meetings', model: 'Plaud Note', serial: 'S1'),
          'Plaud Note · S1');
    });
  });
}
