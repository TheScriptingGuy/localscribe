import 'dart:typed_data';

import 'package:flutter/material.dart' show ThemeMode;
import 'package:flutter_test/flutter_test.dart';
import 'package:localscribe/services/ble/plaud_device.dart';
import 'package:localscribe/services/ble/plaud_sync_controller.dart';
import 'package:localscribe/settings/settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('Plaud settings', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    test('defaults: fast transfer on, auto-sync off, warn at 20%', () async {
      final s = Settings();
      await s.load();
      expect(s.plaudFastTransfer, isTrue);
      expect(s.plaudAutoSync, isFalse);
      expect(s.plaudLowBatteryPercent, 20);
    });

    test('round-trip through shared_preferences', () async {
      final a = Settings()
        ..plaudFastTransfer = false
        ..plaudAutoSync = true
        ..plaudLowBatteryPercent = 0
        ..themeMode = ThemeMode.dark;
      await a.save();
      final b = Settings();
      await b.load();
      expect(b.plaudFastTransfer, isFalse);
      expect(b.plaudAutoSync, isTrue);
      expect(b.plaudLowBatteryPercent, 0);
      expect(b.themeMode, ThemeMode.dark);
    });

    test('each threshold choice survives a save', () async {
      for (final p in plaudLowBatteryChoices) {
        await (Settings()..plaudLowBatteryPercent = p).save();
        final s = Settings();
        await s.load();
        expect(s.plaudLowBatteryPercent, p);
      }
    });

    test('settings saved before these options load with the defaults',
        () async {
      SharedPreferences.setMockInitialValues(
          {'settings_v1': '{"noteLanguage":"nl","liveCaptions":false}'});
      final s = Settings();
      await s.load();
      expect(s.noteLanguage, 'nl');
      expect(s.plaudFastTransfer, isTrue);
      expect(s.plaudAutoSync, isFalse);
      expect(s.plaudLowBatteryPercent, 20);
    });

    test('an unknown threshold falls back to the default', () async {
      SharedPreferences.setMockInitialValues(
          {'settings_v1': '{"plaudLowBatteryPercent":55}'});
      final s = Settings();
      await s.load();
      expect(s.plaudLowBatteryPercent, 20);
    });
  });

  group('plaudAutoSyncAllowed', () {
    final now = DateTime(2026, 11, 30, 12, 0);
    bool allowed({
      bool enabled = true,
      bool syncing = false,
      bool recording = false,
      DateTime? last,
    }) =>
        plaudAutoSyncAllowed(
            enabled: enabled,
            syncing: syncing,
            recording: recording,
            lastAttempt: last,
            now: now);

    test('runs when on and idle, with no earlier attempt', () {
      expect(allowed(), isTrue);
    });

    test('never when the switch is off', () {
      expect(allowed(enabled: false), isFalse);
    });

    test('not while a sync or a recording is running', () {
      expect(allowed(syncing: true), isFalse);
      expect(allowed(recording: true), isFalse);
    });

    test('not more than once every 5 minutes', () {
      expect(allowed(last: now.subtract(const Duration(minutes: 4, seconds: 59))),
          isFalse);
      expect(allowed(last: now.subtract(const Duration(minutes: 5))), isTrue);
      expect(allowed(last: now.subtract(const Duration(hours: 2))), isTrue);
    });
  });

  group('plaudLowBatteryNotice', () {
    test('warns at or below the threshold, without invented hours', () {
      expect(plaudLowBatteryNotice(15, false, 20),
          'Recorder at 15% — charge it soon');
      expect(plaudLowBatteryNotice(20, null, 20), isNotNull);
    });

    test('quiet above the threshold', () {
      expect(plaudLowBatteryNotice(21, false, 20), isNull);
      expect(plaudLowBatteryNotice(15, false, 10), isNull);
    });

    test('off means never', () {
      expect(plaudLowBatteryNotice(1, false, 0), isNull);
    });

    test('quiet while charging', () {
      expect(plaudLowBatteryNotice(5, true, 30), isNull);
    });

    test('names the recorder when asked', () {
      expect(plaudLowBatteryNotice(9, false, 10, label: 'PLAUD NOTE'),
          'PLAUD NOTE at 9% — charge it soon');
    });
  });

  test('plaudAdvertSerial reads 9 bytes at offset 11 as upper-case hex', () {
    final data = Uint8List.fromList([
      0x59, 0x00, 0x02, 0x78, 0x03, 0x04, 0x56, 0x08, 0x02, 0x02, 0x09, //
      0x88, 0x83, 0x18, 0x04, 0x76, 0x71, 0x78, 0x68, 0x8b, //
      0x14, 0x00,
    ]);
    expect(plaudAdvertSerial(data), '88831804767178688B');
    expect(plaudAdvertSerial(Uint8List(19)), isNull);
  });
}
