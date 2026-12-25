import 'package:flutter_test/flutter_test.dart';
import 'package:zcash_wallet/src/features/donation/donation_config.dart';

void main() {
  test('donation is available only on mainnet', () {
    expect(donationFeatureEnabledForNetwork('main'), isTrue);
    expect(donationFeatureEnabledForNetwork(' main '), isTrue);
    expect(donationFeatureEnabledForNetwork('test'), isFalse);
    expect(donationFeatureEnabledForNetwork('regtest'), isFalse);
    expect(donationFeatureEnabledForNetwork('unknown'), isFalse);
    expect(donationFeatureEnabledForNetwork(''), isFalse);
  });
}
