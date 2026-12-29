// l10n-ignore-file: amounts are shown in one form in every language
/// Amounts and transaction ids as the zeconnect screens and answers write them.
library;

/// 21,000,000 ZEC, in zatoshi.
const int _maxZatoshi = 2100000000000000;

const int _zatoshiPerZec = 100000000;

/// [zatoshi] in ZEC, without trailing zeros.
///
/// An app writes these figures, so a count no transaction carries is said as
/// such rather than thrown on.
String formatZec(int zatoshi) {
  if (zatoshi < 0) return 'a negative amount of ZEC';
  if (zatoshi > _maxZatoshi) return 'more ZEC than exists';
  final whole = zatoshi ~/ _zatoshiPerZec;
  final rest = zatoshi % _zatoshiPerZec;
  if (rest == 0) return '$whole ZEC';
  final fraction = rest
      .toString()
      .padLeft(8, '0')
      .replaceFirst(RegExp(r'0+$'), '');
  return '$whole.$fraction ZEC';
}

/// The first characters of a Unified Address a shortened form keeps (ZIP 316).
const int kPayeeAddressHeadLength = 20;

/// [address] as an approval screen shows it on one line: its first
/// [kPayeeAddressHeadLength] characters and an ellipsis, or the whole of it
/// when that saves nothing.
String shortPayeeAddress(String address) =>
    address.length <= kPayeeAddressHeadLength + 2
    ? address
    : '${address.substring(0, kPayeeAddressHeadLength)}…';

/// [storedHex], a transaction id as the wallet's history keeps it (the order
/// its digest is computed in), in the order a send reports it and a block
/// explorer shows it: bytes reversed, lower case. An id that is not 64 hex
/// digits is returned lower-cased.
String txidForDisplay(String storedHex) {
  final hex = storedHex.toLowerCase();
  if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(hex)) return hex;
  return [
    for (var i = hex.length - 2; i >= 0; i -= 2) hex.substring(i, i + 2),
  ].join();
}
