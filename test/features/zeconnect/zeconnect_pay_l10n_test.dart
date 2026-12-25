// Why Vizor cannot pay a request, from Vizor's own preparePayment, read in
// the review screen's language. preparePayment runs from the screen's
// initState, so its strings are read there too.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zcash_wallet/src/core/l10n/app_language.dart';
import 'package:zcash_wallet/src/core/l10n/l10n.dart';
import 'package:zcash_wallet/src/core/theme/app_theme.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_hub.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_screen.dart';
import 'package:zeconnect_wallet/zeconnect_wallet.dart';

import '../../support/direct_mailbox_client.dart';

// Test-network address (zeconnect ffi `fixture_addresses`).
const orchardSaplingUa4 =
    'utest1ynl5yltk5cqjkpvxly9539zpe9ljv96zy8d9ghz7hyh6tjsqplrzssp8e0np9fpwfjkkfrz762rh3ym3plk54qw8nadt7axhq3ydqzkpepys6sfx4zhlacjay0aheg8y509ms9qfgukm53chhzely846cas4k2q2u4gguyvuluujr3g7';

class _Secrets implements SecretStrings {
  final m = <String, String>{};
  @override
  Future<String?> read(String key) async => m[key];
  @override
  Future<void> write(String key, String value) async => m[key] = value;
  @override
  Future<void> delete(String key) async => m.remove(key);
}

IncomingRequest _request() => IncomingRequest(
  Uint8List(16)..[0] = 5,
  'zcash:?address=$orchardSaplingUa4&amount=0.002',
  const [CheckedPayment(address: orchardSaplingUa4, amountZat: 200000, label: null, memo: null, message: null)],
);

Future<void> _pumpReview(WidgetTester t, Locale locale) async {
  final c = ProviderContainer(
    overrides: [
      zeconnectHubProvider.overrideWith((ref) {
        // No account was chosen for the app: preparePayment refuses before
        // it reads the wallet.
        final hub = ZeconnectHub(ref, secrets: _Secrets(), httpClient: directMailboxClient);
        ref.onDispose(hub.dispose);
        return hub;
      }),
    ],
  );
  addTearDown(c.dispose);
  await t.pumpWidget(
    UncontrolledProviderScope(
      container: c,
      child: MaterialApp(
        locale: locale,
        supportedLocales: appSupportedLocales(),
        localizationsDelegates: appLocalizationsDelegates,
        builder: (context, child) =>
            AppTheme(data: AppThemeData.light, child: child!),
        home: ZeconnectReviewScreen(
          request: _request(),
          deps: ZeconnectPayDeps.vizor,
        ),
      ),
    ),
  );
  final cannot = find.byKey(const Key('zeconnect_cannot'));
  for (var i = 0; i < 40 && cannot.evaluate().isEmpty; i++) {
    await t.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await t.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  for (final language in [AppLanguage.en, AppLanguage.ko, AppLanguage.zh]) {
    testWidgets('a request with no account says why in ${language.tag}', (
      t,
    ) async {
      t.view.physicalSize = const Size(430, 1800);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final locale = Locale(language.tag);
      await _pumpReview(t, locale);
      expect(t.takeException(), isNull);
      final expected = lookupAppLocalizations(locale).zeconnectNoAccount;
      final note = t.widget<Text>(find.byKey(const Key('zeconnect_cannot')));
      expect(note.data, contains(expected));
    });
  }
}
