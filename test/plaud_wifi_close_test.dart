import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:localscribe/services/ble/plaud_credentials.dart';
import 'package:localscribe/services/ble/plaud_wifi_close.dart';

void main() {
  group('retryWifiClose', () {
    late Duration now;
    late List<Duration> delays;
    late List<Duration> scans;
    var cancelFlag = false;

    setUp(() {
      now = Duration.zero;
      delays = [];
      scans = [];
      cancelFlag = false;
    });

    /// Runs with a fake clock: each [delay] advances it by that much and each
    /// attempt by [attemptTakes].
    Future<PlaudWifiCloseResult> run(
      Future<bool> Function(int n) result, {
      Duration attemptTakes = Duration.zero,
      PlaudWifiClosePlan plan = const PlaudWifiClosePlan(),
    }) =>
        retryWifiClose(
          plan: plan,
          attempt: (n, scan) async {
            scans.add(scan);
            now += attemptTakes;
            return result(n);
          },
          delay: (d) async {
            delays.add(d);
            now += d;
          },
          cancelled: () => cancelFlag,
          elapsed: () => now,
        );

    test('stops at the first acknowledgement', () async {
      final r = await run((n) async => n == 1);
      expect(r, PlaudWifiCloseResult.closed);
      expect(delays, [const Duration(seconds: 2)]);
      expect(scans, hasLength(1));
    });

    test('backs off 2 s, 5 s, 10 s and gives up after three attempts',
        () async {
      final r = await run((n) async => false);
      expect(r, PlaudWifiCloseResult.failed);
      expect(delays, [
        const Duration(seconds: 2),
        const Duration(seconds: 5),
        const Duration(seconds: 10),
      ]);
      expect(scans, everyElement(const Duration(seconds: 12)));
      expect(scans, hasLength(3));
    });

    test('succeeds on a later attempt', () async {
      final r = await run((n) async => n == 3);
      expect(r, PlaudWifiCloseResult.closed);
      expect(scans, hasLength(3));
    });

    test('an attempt that throws counts as a failure, not a crash', () async {
      final r = await run((n) async {
        if (n < 3) throw StateError('no ble');
        return true;
      });
      expect(r, PlaudWifiCloseResult.closed);
      expect(scans, hasLength(3));
    });

    test('does not start an attempt once the 60 s are used up', () async {
      // 2 + 25 + 5 + 25 = 57 s gone; the 10 s wait takes it past the cap.
      final r = await run((n) async => false,
          attemptTakes: const Duration(seconds: 25));
      expect(r, PlaudWifiCloseResult.failed);
      expect(scans, hasLength(2));
    });

    test('a scan never runs past the cap', () async {
      // After 2 s + 43 s + 5 s only 10 s of the minute is left.
      final r = await run((n) async => false,
          attemptTakes: const Duration(seconds: 43));
      expect(r, PlaudWifiCloseResult.failed);
      expect(scans.first, const Duration(seconds: 12));
      expect(scans[1], const Duration(seconds: 10));
    });

    test('cancel before the first attempt does nothing at all', () async {
      cancelFlag = true;
      final r = await run((n) async => true);
      expect(r, PlaudWifiCloseResult.cancelled);
      expect(delays, isEmpty);
      expect(scans, isEmpty);
    });

    test('cancel during an attempt stops the retries', () async {
      final r = await run((n) async {
        cancelFlag = true;
        return false;
      });
      expect(r, PlaudWifiCloseResult.cancelled);
      expect(scans, hasLength(1));
    });

    test('cancel during a wait skips that attempt', () async {
      final r = await retryWifiClose(
        attempt: (n, scan) async {
          scans.add(scan);
          return false;
        },
        delay: (d) async {
          delays.add(d);
          cancelFlag = true;
        },
        cancelled: () => cancelFlag,
        elapsed: () => now,
      );
      expect(r, PlaudWifiCloseResult.cancelled);
      expect(scans, isEmpty);
    });

    test('an acknowledgement wins over a cancel pressed during the attempt',
        () async {
      final r = await run((n) async {
        cancelFlag = true;
        return true;
      });
      expect(r, PlaudWifiCloseResult.closed);
    });
  });

  group('wifiClosePending flag', () {
    PlaudDeviceCred cred({bool pending = false}) => PlaudDeviceCred(
        serial: 'S1',
        name: 'PLAUD NOTE',
        publicKey: Uint8List(256),
        wifiClosePending: pending);

    test('defaults to off and is left out of the file then', () {
      expect(cred().wifiClosePending, isFalse);
      expect(cred().toJson().containsKey('wifiClosePending'), isFalse);
    });

    test('is written and read back when set', () {
      final j = cred(pending: true).toJson();
      expect(j['wifiClosePending'], isTrue);
      expect(PlaudDeviceCred.fromJson(j).wifiClosePending, isTrue);
    });

    test('files from before it existed (or with junk) read as off', () {
      final base = cred().toJson();
      expect(PlaudDeviceCred.fromJson(base).wifiClosePending, isFalse);
      for (final junk in <Object?>[null, 'yes', 1, 0, false]) {
        expect(
            PlaudDeviceCred.fromJson({...base, 'wifiClosePending': junk})
                .wifiClosePending,
            isFalse,
            reason: 'value $junk');
      }
    });

    test('survives the accounts file', () {
      final account = PlaudAccount(
          userId: 'u1', devices: [cred(pending: true), cred()..name = 'B']);
      final back = PlaudCredentials.parseAccounts({
        'version': 2,
        'accounts': [account.toJson()],
      });
      expect(back.single.devices.first.wifiClosePending, isTrue);
      expect(back.single.devices.last.wifiClosePending, isFalse);
    });
  });
}
