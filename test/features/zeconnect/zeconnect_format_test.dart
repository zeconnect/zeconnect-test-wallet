import 'package:flutter_test/flutter_test.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_format.dart';

void main() {
  test('an amount is written exactly, without trailing zeros', () {
    expect(formatZec(0), '0 ZEC');
    expect(formatZec(1), '0.00000001 ZEC');
    expect(formatZec(100000000), '1 ZEC');
    expect(formatZec(110000000), '1.1 ZEC');
    expect(formatZec(1000000000), '10 ZEC');
    expect(formatZec(2099999999999999), '20999999.99999999 ZEC');
  });

  test('an amount no transaction carries is not written as a number', () {
    expect(formatZec(2100000000000000), '21000000 ZEC');
    expect(formatZec(2100000000000001), 'more ZEC than exists');
    expect(formatZec(-1), 'a negative amount of ZEC');
  });

  test('a transaction id is shown with its bytes reversed', () {
    final stored = '0A${'00' * 30}ff';
    expect(txidForDisplay(stored), 'ff${'00' * 30}0a');
    expect(txidForDisplay(txidForDisplay(stored)), stored.toLowerCase());
  });

  test('an id that is not 64 hex digits is only lower-cased', () {
    expect(txidForDisplay('ABC'), 'abc');
    expect(txidForDisplay(''), '');
    expect(txidForDisplay('G' * 64), 'g' * 64);
  });

  test('a shortened address keeps its first 20 characters', () {
    final whole = 'utest1${'q' * 100}';
    expect(shortPayeeAddress(whole), 'utest1${'q' * 14}…');
    expect(shortPayeeAddress('a' * 23), '${'a' * 20}…');
    // Nothing is cut where the ellipsis would save nothing.
    for (final n in [0, 19, 20, 21, 22]) {
      expect(shortPayeeAddress('a' * n), 'a' * n);
    }
  });
}
