import 'package:flutter_test/flutter_test.dart';
import 'package:localscribe/services/ble/plaud_protocol.dart';

void main() {
  group('plaudProgressFraction', () {
    test('is received over the file size, with no 1 MB wrap', () {
      expect(plaudProgressFraction(0, 4000000), 0);
      expect(plaudProgressFraction(1000000, 4000000), 0.25);
      // The old code took bytesReceived % 1000000, which restarted at 0 here.
      expect(plaudProgressFraction(2000000, 4000000), 0.5);
      expect(plaudProgressFraction(4000000, 4000000), 1);
    });

    test('is clamped to 0..1', () {
      expect(plaudProgressFraction(5000, 4000), 1);
      expect(plaudProgressFraction(-5, 4000), 0);
    });

    test('is null (indeterminate) when the size is unknown or zero', () {
      expect(plaudProgressFraction(100, null), isNull);
      expect(plaudProgressFraction(100, 0), isNull);
      expect(plaudProgressFraction(100, -1), isNull);
    });
  });
}
