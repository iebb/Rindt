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
