import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localscribe/ui/mfa_code.dart';

void main() {
  group('normalizeMfaCode', () {
    test('drops spaces and dashes from a pasted 6-digit code', () {
      expect(normalizeMfaCode('123 456', backup: false), '123456');
      expect(normalizeMfaCode('123-456', backup: false), '123456');
      expect(normalizeMfaCode(' 123 - 456 \n', backup: false), '123456');
    });

    test('keeps at most 6 digits', () {
      expect(normalizeMfaCode('1234567890', backup: false), '123456');
    });

    test('a backup code keeps letters, digits and dashes but not spaces', () {
      expect(normalizeMfaCode(' AB12-cd34 efgh ', backup: true), 'AB12-cd34efgh');
      expect(normalizeMfaCode('abcdefghijkl', backup: true), 'abcdefghijkl');
    });
  });

  group('MfaCodeFormatter', () {
    const old = TextEditingValue.empty;

    test('a pasted code with a space lands as 6 digits, cursor at the end', () {
      final v = const MfaCodeFormatter(backup: false).formatEditUpdate(
          old,
          const TextEditingValue(
              text: '529 795', selection: TextSelection.collapsed(offset: 7)));
      expect(v.text, '529795');
      expect(v.selection.baseOffset, 6);
    });

    test('a clean edit is passed through untouched', () {
      const nv = TextEditingValue(
          text: '12', selection: TextSelection.collapsed(offset: 1));
      expect(const MfaCodeFormatter(backup: false).formatEditUpdate(old, nv),
          same(nv));
    });

    test('backup mode has no 6 character limit', () {
      final v = const MfaCodeFormatter(backup: true).formatEditUpdate(
          old,
          const TextEditingValue(
              text: 'abcd1234efgh',
              selection: TextSelection.collapsed(offset: 12)));
      expect(v.text, 'abcd1234efgh');
    });
  });
}
