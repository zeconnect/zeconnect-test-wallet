// Taps on the buttons that pay or pair, which wait before they take one
// (lib/src/features/zeconnect/zeconnect_consent.dart).
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zcash_wallet/src/core/widgets/app_button.dart';

/// Whether the [AppButton] keyed [key] takes taps.
bool live(WidgetTester t, String key) => t.widget<AppButton>(find.byKey(Key(key))).onPressed != null;

/// Pumps until the button keyed [key] takes taps. Real time passes too, for
/// a poll of the mailbox that starts meanwhile to end.
Future<void> armed(WidgetTester t, String key) async {
  for (var i = 0; i < 60 && !live(t, key); i++) {
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await t.pump(const Duration(milliseconds: 50));
  }
  expect(live(t, key), isTrue, reason: '$key takes taps');
}

Future<void> tapConsent(WidgetTester t, String key) async {
  await armed(t, key);
  await t.tap(find.byKey(Key(key)));
}
