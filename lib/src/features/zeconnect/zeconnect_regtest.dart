/// Development only: pairing a regtest Vizor with an app.
///
/// CONNECT §6.1 has two networks, main and test, so a regtest wallet cannot
/// declare its own. With `--dart-define=VIZOR_ZECONNECT_REGTEST_AS_TEST=true`
/// in a debug build on regtest, Vizor declares test and pays each testnet
/// Sapling address the app sends to the regtest Sapling address with the
/// same 43 bytes (regtest keys are testnet keys, coin type 1; only the
/// Bech32 prefix differs). Any other address is refused. A release build,
/// or any network but regtest, never does this.
library;

import 'package:flutter/foundation.dart';

const kZeconnectRegtestAsTest = bool.fromEnvironment(
  'VIZOR_ZECONNECT_REGTEST_AS_TEST',
);

bool zeconnectRegtestBridge(String vizorNetworkName) =>
    kDebugMode && kZeconnectRegtestAsTest && vizorNetworkName == 'regtest';

const _testHrp = 'ztestsapling';
const _regtestHrp = 'zregtestsapling';
const _charset = 'qpzry9x8gf2tvdw0s3jn54khce6mua7l';

int _polymod(List<int> values) {
  const gen = [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3];
  var chk = 1;
  for (final v in values) {
    final top = chk >> 25;
    chk = (chk & 0x1ffffff) << 5 ^ v;
    for (var i = 0; i < 5; i++) {
      if ((top >> i) & 1 == 1) chk ^= gen[i];
    }
  }
  return chk;
}

List<int> _expand(String hrp) => [
  for (final c in hrp.codeUnits) c >> 5,
  0,
  for (final c in hrp.codeUnits) c & 31,
];

/// The regtest encoding of the testnet Sapling address [address], or null
/// when [address] is not one (BIP 173 checksum, Sapling prefix, 43 bytes;
/// Sapling addresses exceed BIP 173's 90-character bound, which is not
/// applied).
String? saplingTestToRegtest(String address) {
  final a = address.toLowerCase();
  if (a != address || !a.startsWith('${_testHrp}1')) return null;
  final data = <int>[];
  for (final c in a.substring(_testHrp.length + 1).split('')) {
    final v = _charset.indexOf(c);
    if (v < 0) return null;
    data.add(v);
  }
  if (data.length < 6 || _polymod([..._expand(_testHrp), ...data]) != 1) {
    return null;
  }
  final payload = data.sublist(0, data.length - 6);
  // 43 bytes are 344 bits: 69 five-bit groups, the last padded with zeros.
  if (payload.length != 69) return null;
  final values = [..._expand(_regtestHrp), ...payload, 0, 0, 0, 0, 0, 0];
  final mod = _polymod(values) ^ 1;
  final checksum = [for (var i = 0; i < 6; i++) (mod >> 5 * (5 - i)) & 31];
  return '${_regtestHrp}1${[...payload, ...checksum].map((v) => _charset[v]).join()}';
}

/// [uri] with every address in [addresses] replaced by its regtest
/// encoding, or null when any of them has none.
String? regtestUri(String uri, Iterable<String> addresses) {
  var out = uri;
  for (final a in addresses.toSet()) {
    final r = saplingTestToRegtest(a);
    if (r == null) return null;
    out = out.replaceAll(a, r);
  }
  return out;
}
