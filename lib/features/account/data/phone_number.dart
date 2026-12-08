/// Builds an E.164 number (`+` and 8 to 15 digits, the first not 0) from a
/// country calling code and the number as the user typed it, or returns
/// null when it cannot be one.
///
/// The national number may include spaces, dashes, dots and brackets, and
/// one leading trunk `0` (Bangladesh: `01712 345678` with +880 is
/// `+8801712345678`). A number typed with its own `+` or `00` prefix
/// ignores [countryCode].
String? toE164({required String countryCode, required String number}) {
  final typed = number.trim();
  String digits;
  if (typed.startsWith('+') || typed.startsWith('00')) {
    digits = typed.replaceAll(RegExp(r'\D'), '');
    if (typed.startsWith('00')) digits = digits.substring(2);
  } else {
    final cc = countryCode.replaceAll(RegExp(r'\D'), '');
    var national = typed.replaceAll(RegExp(r'\D'), '');
    if (cc.isEmpty || national.isEmpty) return null;
    if (national.startsWith('0')) national = national.substring(1);
    digits = '$cc$national';
  }
  if (typed.replaceAll(RegExp(r'[\d\s\-.()+]'), '').isNotEmpty) return null;
  if (!RegExp(r'^[1-9]\d{7,14}$').hasMatch(digits)) return null;
  return '+$digits';
}
