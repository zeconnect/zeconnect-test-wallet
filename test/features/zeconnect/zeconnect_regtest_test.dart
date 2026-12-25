import 'package:flutter_test/flutter_test.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_regtest.dart';

// From `cargo run --example zeconnect_regtest_payees` (zcash_address):
// the default Sapling address of m/32'/1'/0' for two BIP 39 test phrases.
const pairs = [
  (
    'ztestsapling1fmq2ufux3gm0v8qf7x585wj56le4wjfsqsj27zprjghntrerntggg507hxh2ydcdkn7sxcjds0x',
    'zregtestsapling1fmq2ufux3gm0v8qf7x585wj56le4wjfsqsj27zprjghntrerntggg507hxh2ydcdkn7sx8kya7p',
  ),
  (
    'ztestsapling1trslq2e2j2p9khm9f2k82dn4f5yqzecmcx70wug077x43rgwfv4r6rtvzrsqyfsz0qmmsccdnuf',
    'zregtestsapling1trslq2e2j2p9khm9f2k82dn4f5yqzecmcx70wug077x43rgwfv4r6rtvzrsqyfsz0qmms8uy7dw',
  ),
];

void main() {
  test('re-encodes testnet Sapling as regtest, as zcash_address does', () {
    for (final (t, r) in pairs) {
      expect(saplingTestToRegtest(t), r);
    }
  });

  test('refuses anything but a testnet Sapling address', () {
    final (t, r) = pairs.first;
    expect(saplingTestToRegtest(r), isNull); // already regtest
    expect(saplingTestToRegtest(t.toUpperCase()), isNull);
    // one character changed: checksum fails
    final flipped = '${t.substring(0, t.length - 1)}${t.endsWith('q') ? 'p' : 'q'}';
    expect(saplingTestToRegtest(flipped), isNull); // checksum fails
    expect(saplingTestToRegtest('zs1qszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgutvt7d'), isNull);
    expect(saplingTestToRegtest(
        'utest1dgxp9ecyjckf62qra442g6dhhsgn6eer85eje7d279zjnyawqmh8dp70lrx82advlw5es3d5c3meyh39rc50c55xyeh6clmugg5hgwga'), isNull);
    expect(saplingTestToRegtest('ztestsapling1'), isNull);
  });

  test('a URI is bridged whole or not at all', () {
    final (a, ra) = pairs[0];
    final (b, rb) = pairs[1];
    final uri = 'zcash:?address.1=$a&amount.1=0.1&address.2=$b&amount.2=0.2&label.2=Ben';
    expect(regtestUri(uri, [a, b]),
        'zcash:?address.1=$ra&amount.1=0.1&address.2=$rb&amount.2=0.2&label.2=Ben');
    expect(regtestUri('zcash:$a?amount=1&address.1=utest1x&amount.1=1', [a, 'utest1x']), isNull);
  });

  test('off in tests: no debug define, so no bridge', () {
    expect(zeconnectRegtestBridge('regtest'), kZeconnectRegtestAsTest);
    expect(zeconnectRegtestBridge('test'), isFalse);
    expect(zeconnectRegtestBridge('main'), isFalse);
  });
}
