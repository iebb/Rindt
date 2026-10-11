String normalizeDialNumber(String number, {String countryCode = '86'}) {
  var value = number.trim();
  if (!RegExp(r'^[0-9*#+]+$').hasMatch(value)) {
    value = value.replaceAll(RegExp(r'[^0-9*#+]'), '');
  }
  if (value.startsWith('86') && value.length == 13) {
    value = '+86${value.substring(2)}';
  }
  if (value.startsWith('00')) value = '+${value.substring(2)}';
  if (value.startsWith('0')) value = value.substring(1);
  if (value.startsWith('+')) return value;
  final code = countryCode.replaceAll('+', '');
  return '+$code$value';
}

/// Mainland service hotlines in the yellow pages need a city prefix when
/// called through the voice service. Carrier numbers such as 10086 do not.
bool needsMainlandAreaCode(String number, {String countryCode = '86'}) {
  final value = _dialDigits(number);
  if (value.startsWith('+86')) {
    return RegExp(r'^95[0-9]{3}$').hasMatch(value.substring(3));
  }
  return countryCode.replaceAll('+', '') == '86' &&
      RegExp(r'^95[0-9]{3}$').hasMatch(value);
}

String normalizeIosDialNumber(String number, {String countryCode = '86'}) {
  var value = _dialDigits(number);
  if (value.isEmpty) return '';
  if (needsMainlandAreaCode(value, countryCode: countryCode)) {
    final hotline = value.startsWith('+86') ? value.substring(3) : value;
    return '+86755$hotline';
  }
  // An explicit country code can still contain the domestic trunk prefix.
  if (value.startsWith('+860')) value = '+86${value.substring(4)}';
  return normalizeDialNumber(value, countryCode: countryCode);
}

String _dialDigits(String number) {
  final value = number.trim().replaceAll(RegExp(r'[^0-9*#+]'), '');
  return value.startsWith('00') ? '+${value.substring(2)}' : value;
}
