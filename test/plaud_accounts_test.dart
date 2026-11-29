import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:localscribe/models/recording.dart';
import 'package:localscribe/services/ble/plaud_credentials.dart';

Map<String, dynamic> _device(String serial) => {
      'serial': serial,
      'name': 'Note $serial',
      'publicKeyHex': '00' * 256,
    };

void main() {
  group('PlaudCredentials.parseAccounts', () {
    test('reads the old single-account file as one account', () {
      final accounts = PlaudCredentials.parseAccounts({
        'userId': 'u1',
        'accessToken': 'tok',
        'rsaPrivateKeyPem': 'PEM',
        'devices': [_device('888A')],
      });
      expect(accounts, hasLength(1));
      expect(accounts.first.userId, 'u1');
      expect(accounts.first.accessToken, 'tok');
      expect(accounts.first.rsaPrivateKeyPem, 'PEM');
      expect(accounts.first.devices.single.serial, '888A');
      expect(accounts.first.email, '');
      // No email saved: the row reads "Plaud account" with a short id.
      expect(accounts.first.label, 'Plaud account');
      expect(accounts.first.shortId, 'u1');
      expect(accounts.first.fullLabel, 'Plaud account · u1');
      expect(accounts.first.isConfigured, isTrue);
    });

    test('an old file without a user id has no account', () {
      expect(PlaudCredentials.parseAccounts({'devices': []}), isEmpty);
      expect(PlaudCredentials.parseAccounts({'userId': ''}), isEmpty);
    });

    test('reads a v2 file with several accounts', () {
      final accounts = PlaudCredentials.parseAccounts({
        'version': 2,
        'accounts': [
          {
            'userId': 'u1',
            'email': 'a@example.com',
            'rsaPrivateKeyPem': 'K1',
            'devices': [_device('1')],
          },
          {
            'userId': 'u2',
            'email': 'b@example.com',
            'refreshToken': 'r2',
            'apiBase': 'https://api.plaud.ai',
            'rsaPrivateKeyPem': 'K2',
            'devices': [_device('2'), _device('3')],
          },
        ],
      });
      expect(accounts.map((a) => a.userId), ['u1', 'u2']);
      expect(accounts[0].label, 'a@example.com');
      expect(accounts[0].fullLabel, 'a@example.com');
      expect(accounts[1].refreshToken, 'r2');
      expect(accounts[1].apiBase, 'https://api.plaud.ai');
      expect(accounts[1].devices.map((d) => d.serial), ['2', '3']);
    });

    test('an account round-trips through json', () {
      final a = PlaudAccount(
        userId: 'u9',
        email: 'x@example.com',
        accessToken: 'a',
        refreshToken: 'r',
        apiBase: 'https://api.plaud.ai',
        rsaPrivateKeyPem: 'PEM',
        devices: [
          PlaudDeviceCred(
              serial: 'S1', name: 'One', publicKey: Uint8List(256)..[0] = 7),
        ],
      );
      final b = PlaudAccount.fromJson(a.toJson());
      expect(b.userId, 'u9');
      expect(b.email, 'x@example.com');
      expect(b.refreshToken, 'r');
      expect(b.devices.single.publicKey[0], 7);
    });

    test('an account without a key or devices is not configured', () {
      expect(PlaudAccount(userId: 'u').isConfigured, isFalse);
      expect(
          PlaudAccount(userId: 'u', rsaPrivateKeyPem: 'K').isConfigured, isFalse);
    });
  });

  group('Recording Plaud fields', () {
    test('round-trip and stay optional for older recordings', () {
      final r = Recording(
        id: 'r1',
        title: 't',
        createdAt: DateTime(2026, 1, 1),
        audioFile: 'audio.opus',
        source: RecordingSource.plaud,
        deviceFileId: 123,
        plaudSerial: 'S1',
        plaudAccountId: 'u1',
        plaudCloudId: 'c1',
      );
      final back = Recording.fromJson(r.toJson());
      expect(back.plaudSerial, 'S1');
      expect(back.plaudAccountId, 'u1');
      expect(back.plaudCloudId, 'c1');

      final old = Recording.fromJson({
        'id': 'r0',
        'title': 'old',
        'createdAt': '2026-01-01T00:00:00.000',
        'audioFile': 'audio.opus',
        'source': 'plaud',
        'deviceFileId': 5,
      });
      expect(old.plaudSerial, isNull);
      expect(old.plaudAccountId, isNull);
      expect(old.plaudCloudId, isNull);
      expect(old.toJson().containsKey('plaudSerial'), isFalse);
    });
  });

  group('PlaudAccount.tokenExpiry', () {
    test('round-trips through JSON as an ISO-8601 time', () {
      final exp = DateTime.utc(2026, 11, 30, 8, 30);
      final a = PlaudAccount(userId: 'u1', accessToken: 'at', tokenExpiry: exp);
      final j = a.toJson();
      expect(j['tokenExpiry'], '2026-11-30T08:30:00.000Z');
      final back = PlaudAccount.fromJson(j);
      expect(back.tokenExpiry, exp);
    });

    test('is left out of the JSON when unknown', () {
      expect(PlaudAccount(userId: 'u1').toJson().containsKey('tokenExpiry'),
          isFalse);
    });

    test('loads an old file without it as null', () {
      final accounts = PlaudCredentials.parseAccounts({
        'version': 2,
        'accounts': [
          {'userId': 'u1', 'accessToken': 'tok', 'devices': []},
        ],
      });
      expect(accounts.single.tokenExpiry, isNull);
    });

    test('reads epoch milliseconds and ignores junk', () {
      final ms = DateTime.utc(2026, 11, 30).millisecondsSinceEpoch;
      final fromMs = PlaudAccount.fromJson({'userId': 'u', 'tokenExpiry': ms});
      expect(fromMs.tokenExpiry!.millisecondsSinceEpoch, ms);
      final junk = PlaudAccount.fromJson({'userId': 'u', 'tokenExpiry': 'nope'});
      expect(junk.tokenExpiry, isNull);
    });
  });

  group('PlaudAccount.label', () {
    test('uses the email when there is one', () {
      final a = PlaudAccount(userId: 'abcdef123456', email: 'me@example.com');
      expect(a.label, 'me@example.com');
      expect(a.fullLabel, 'me@example.com');
    });

    test('without an email it is "Plaud account" plus the first 6 id chars',
        () {
      final a = PlaudAccount(userId: 'abcdef123456');
      expect(a.label, 'Plaud account');
      expect(a.shortId, 'abcdef');
      expect(a.fullLabel, 'Plaud account · abcdef');
    });

    test('a signed-in email replaces the fallback', () {
      final a = PlaudAccount(userId: 'abcdef123456');
      a.email = 'me@example.com';
      expect(a.label, 'me@example.com');
    });
  });
}
