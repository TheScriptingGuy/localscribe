import 'package:flutter/services.dart';

/// Cleans up a two-step-verification code as typed or pasted.
///
/// Authenticator and email codes are 6 digits, often shown as "123 456" or
/// "123-456": everything but digits is dropped and the result is cut to 6.
/// A [backup] code is free text of unknown shape, so only whitespace goes
/// (dashes may be part of it).
String normalizeMfaCode(String raw, {required bool backup}) {
  if (backup) return raw.replaceAll(RegExp(r'\s'), '');
  final digits = raw.replaceAll(RegExp(r'[^0-9]'), '');
  return digits.length > 6 ? digits.substring(0, 6) : digits;
}

/// Applies [normalizeMfaCode] to every edit, so a pasted "123 456" lands as
/// "123456" in the field.
class MfaCodeFormatter extends TextInputFormatter {
  const MfaCodeFormatter({required this.backup});

  final bool backup;

  @override
  TextEditingValue formatEditUpdate(
      TextEditingValue oldValue, TextEditingValue newValue) {
    final text = normalizeMfaCode(newValue.text, backup: backup);
    if (text == newValue.text) return newValue;
    return TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
  }
}
