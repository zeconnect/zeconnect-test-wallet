// Mobile, on a device of its own and no chain: the review of an app's request
// shows its whole memo, and closes when the request expires and when the app
// takes it back; the app hears which. The app side is the package's TestApp
// over a mailbox on this machine. The review's proposal is the test's own
// (there is no chain to propose on), read from the request by Vizor's Rust,
// and the wallet is created at a fixed height; nothing is signed.
//
//   zeconnect-mailbox 127.0.0.1:18797            # prints keys_hash <64 hex>
//   zeconnect-ohttp-relay 127.0.0.1:18798 http://127.0.0.1:18797/.well-known/ohttp-gateway
//   fvm flutter test integration_test/zeconnect_request_end_test.dart -d <device> \
//     --dart-define=VIZOR_FORM_FACTOR=mobile --dart-define=VIZOR_ZECONNECT=true \
//     --dart-define=ZCASH_DEFAULT_NETWORK=regtest \
//     --dart-define=VIZOR_ZECONNECT_REGTEST_AS_TEST=true \
//     --dart-define=ZCASH_E2E_LIGHTWALLETD_URL=http://127.0.0.1:9 \
//     --dart-define=ZC_RELAY=http://127.0.0.1:18797 \
//     --dart-define=ZC_OHTTP_RELAY=http://127.0.0.1:18798/ --dart-define=ZC_KEYS_HASH=<64 hex>
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:integration_test/integration_test.dart';
import 'package:zcash_wallet/app.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_hub.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_logic.dart'
    show PayEnd;
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_native.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_pay.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_screen.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_store.dart';
import 'package:zcash_wallet/src/core/l10n/l10n.dart';
import 'package:zcash_wallet/src/providers/rpc_endpoint_failover_provider.dart';
import 'package:zcash_wallet/src/rust/api/sync.dart' as rust_sync;
import 'package:zeconnect_wallet/src/ffi/zeconnect_ffi.dart' as ffi;
import 'package:zeconnect_wallet/testing.dart';
import 'package:zeconnect_wallet/zeconnect_wallet.dart' hide PreparedPayment;

import 'regtest_mobile_zeconnect_test.dart'
    show
        closeHomePrompts,
        keyText,
        keysHashHex,
        ohttpRelay,
        openRequestReview,
        orchardUa,
        relay,
        tapKey,
        tolerateMissingZecIcon,
        waitKey;
import 'support/mobile_regtest_flow.dart';

const _memo = 'Dinner, row 1\nrow 2 \u{e9} \u{1f35c}';

int _now() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

/// Proposals of the test's own: what they pay is read from the request by
/// Vizor's Rust.
class _Proposals {
  int prepared = 0, released = 0, paid = 0;

  late final deps = ZeconnectPayDeps(
    prepare: (ref, hub, request) async {
      final (shown, why) = reviewPayments(
        lookupAppLocalizations(const Locale('en')),
        request.payments,
        await rust_sync.paymentUriOutputs(paymentUri: request.uri),
      );
      if (shown == null) return (null, why);
      prepared++;
      return (
        PreparedPayment(
          request: request,
          accountUuid: hub.accountUuid!,
          sendFlowId: 'none',
          proposal: rust_sync.ProposalResult(
            proposalId: BigInt.zero,
            needsSaplingParams: false,
            feeZatoshi: BigInt.from(10000),
          ),
          payments: shown,
        ),
        null,
      );
    },
    release: (ref, p) async => released++,
    pay: (ref, hub, p) async {
      paid++;
      return const PayEnd(NotBuilt('test'), told: false);
    },
  );
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(initializeZcashWalletRuntime);

  testWidgets(
    'a request is reviewed with its memo, expires and is taken back',
    (tester) async {
      expect(relay, startsWith('http://127.0.0.1:'));
      expect(keysHashHex.length, 64);
      tolerateRenderOverflows();
      tolerateMissingZecIcon();
      final proposals = _Proposals();
      Future<Widget> vizor() => buildBootstrappedZcashWalletApp(
        overrides: [
          zeconnectPayDepsProvider.overrideWithValue(proposals.deps),
          // A wallet is created at the chain's height; there is no chain.
          rpcEndpointFailoverLatestBlockHeightGetterProvider.overrideWithValue(
            (_, _) async => BigInt.from(1000),
          ),
        ],
      );
      ZeconnectHub hubOf() => ProviderScope.containerOf(
        tester.element(find.byType(ZcashWalletApp)),
      ).read(zeconnectHubProvider);
      // Holds the screen for a screenshot taken from outside.
      Future<void> shot(String name) async {
        logE2e('SHOT $name');
        await settle(tester, const Duration(seconds: 6));
      }

      addTearDown(cleanupE2eWalletState);
      await cleanupE2eWalletState();
      await tester.pumpWidget(await vizor());
      await createWalletWithPasscode(tester);
      expect(zeconnectAvailable, isTrue, reason: 'the native library loaded');
      await closeHomePrompts(tester);
      GoRouter.of(
        tester.element(find.byType(Scaffold).first),
      ).push('/connect-app');
      await waitKey(tester, 'zeconnect_offer_field');
      final app = TestApp(
        ffi.MailboxRoute(
          relay: relay,
          ohttpRelay: ohttpRelay,
          keysHash: Uint8List.fromList([
            for (var i = 0; i < 64; i += 2)
              int.parse(keysHashHex.substring(i, i + 2), radix: 16),
          ]),
        ),
        _now,
        hello: const AppHello(
          appName: 'Splitz',
          maxZat: 2100000000000000,
          returnLink: null,
        ),
      );
      addTearDown(app.close);
      await tester.enterText(
        find.byKey(const Key('zeconnect_offer_field')),
        await app.offer(),
      );
      await tapKey(tester, 'zeconnect_paste_connect');
      for (var i = 0; i < 240 && !await app.acceptMsg1(); i++) {
        await tester.pump(const Duration(milliseconds: 250));
      }
      expect(app.wallet!.lifecycle, isTrue);
      await waitKey(tester, 'zeconnect_code');
      expect(keyText(tester, 'zeconnect_code'), app.code);
      await tapKey(tester, 'zeconnect_confirm');
      await waitKey(tester, 'zeconnect_paired');
      // The app hears that the person confirmed the code.
      for (
        var i = 0;
        i < 60 && !app.session!.info().walletConfirmed;
        i++
      ) {
        await app.nextEvent(tries: 1);
        await tester.pump(const Duration(milliseconds: 250));
      }
      expect(app.session!.info().walletConfirmed, isTrue);
      logE2e('END paired and confirmed');

      Future<Event> next() async {
        for (var i = 0; i < 240; i++) {
          if (await app.nextEvent(tries: 1) case final event?) return event;
          await tester.pump(const Duration(milliseconds: 250));
        }
        fail('no event from the wallet');
      }

      Future<Uint8List> request(int zat, {int seconds = 3600}) => app.request([
        PaymentSpec(address: orchardUa, amountZat: zat, label: 'Asha'),
      ], expires: _now() + seconds);

      Future<void> closes(Uint8List id, String key, String reason) async {
        await waitKey(tester, key, seconds: 90);
        expect(find.byKey(const Key('zeconnect_approve')), findsNothing);
        expect(find.byKey(const Key('zeconnect_decline')), findsNothing);
        final result = (await next() as EventPaymentResult).result;
        expect(hexOf(result.requestId), hexOf(id));
        expect((result.status, result.reason), (ResultStatus.notBuilt, reason));
        logE2e('END $key, the app heard "${result.reason}"');
        await shot(key);
        await Navigator.of(tester.element(find.byKey(Key(key)))).maybePop();
        await settle(tester, const Duration(seconds: 1));
      }

      // A request that ends by its end time.
      final late = await request(1000, seconds: 25);
      await openRequestReview(tester, idHex: hexOf(late));
      await waitKey(tester, 'zeconnect_approve');
      await shot('open');
      await closes(late, 'zeconnect_request_expired', requestExpiredReason);

      // One the app takes back while it is reviewed.
      final back = await request(2000);
      await openRequestReview(tester, idHex: hexOf(back));
      await waitKey(tester, 'zeconnect_approve');
      await app.withdraw(back);
      await closes(back, 'zeconnect_request_withdrawn', requestWithdrawnReason);

      // One with a memo. An app that uses this core names none, so the saved
      // request is given one and Vizor is started again over it.
      final hub = hubOf()..pause();
      final noted = await request(3000);
      expect(hub.claimReview(hexOf(noted)), isTrue);
      for (var i = 0; i < 120 && !hub.holds(hexOf(noted)); i++) {
        await hub.connector!.poll();
        await tester.pump(const Duration(milliseconds: 250));
      }
      await tester.pumpWidget(const SizedBox());
      await settle(tester, const Duration(seconds: 1));
      final secrets = AppSecretStrings();
      final saved =
          jsonDecode(
                utf8.decode(
                  base64Decode((await secrets.read(kZeconnectConnectorKey))!),
                ),
              )
              as Map<String, dynamic>;
      final r = (saved['requests'] as List).single as Map;
      r['uri'] =
          '${r['uri']}&memo=${base64Url.encode(utf8.encode(_memo)).replaceAll('=', '')}';
      ((r['payments'] as List).single as Map)['memo'] = _memo;
      await secrets.write(
        kZeconnectConnectorKey,
        base64Encode(utf8.encode(jsonEncode(saved))),
      );
      // The same process: it is still unlocked.
      await tester.pumpWidget(await vizor());
      await waitForHome(tester);
      await openRequestReview(tester, idHex: hexOf(noted));
      await waitKey(tester, 'zeconnect_approve');
      expect(
        tester
            .widget<SelectableText>(find.byKey(const Key('zeconnect_memo_0')))
            .data,
        _memo,
      );
      logE2e('END memo shown whole');
      await shot('memo');
      await app.withdraw(noted);
      await closes(
        noted,
        'zeconnect_request_withdrawn',
        requestWithdrawnReason,
      );
      expect((proposals.prepared, proposals.released, proposals.paid), (3, 3, 0));
      await hubOf().disconnect();
      logE2e('END done');
    },
    timeout: const Timeout(Duration(minutes: 12)),
  );
}
