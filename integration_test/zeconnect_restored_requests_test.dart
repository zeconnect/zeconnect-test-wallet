// Mobile, on a device of its own and no chain: requests Vizor saved, then
// restored under rules that now refuse them, are answered from Vizor's
// record and never offered. Runs twice over one install, the process killed
// in between; the first run leaves a file that tells the second what to
// expect. The app side is the package's TestApp over a mailbox reached by
// https, so the native library may be the release one. Nothing is paid.
//
//   fvm flutter drive --driver=test_driver/integration_test.dart \
//     --target=integration_test/zeconnect_restored_requests_test.dart -d <device> \
//     --keep-app-running --dart-define=VIZOR_FORM_FACTOR=mobile \
//     --dart-define=VIZOR_ZECONNECT=true --dart-define=ZC_RELAY=<https mailbox> \
//     --dart-define=ZC_OHTTP_RELAY=<https relay>/ --dart-define=ZC_KEYS_HASH=<64 hex>
//   (kill the app, then the same command without --keep-app-running)
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:integration_test/integration_test.dart';
import 'package:zcash_wallet/app.dart';
import 'package:zcash_wallet/src/core/storage/wallet_paths.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_hub.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_logic.dart'
    show RecordState, RequestRecord;
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_native.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_store.dart';
import 'package:zeconnect_wallet/src/ffi/zeconnect_ffi.dart' as ffi;
import 'package:zeconnect_wallet/testing.dart';
import 'package:zeconnect_wallet/zeconnect_wallet.dart'
    hide RecordState, RequestRecord;

import 'regtest_mobile_zeconnect_test.dart'
    show
        closeHomePrompts,
        keyText,
        keysHashHex,
        ohttpRelay,
        relay,
        tapKey,
        tolerateMissingZecIcon,
        waitKey;
import 'support/mobile_regtest_flow.dart';

// The all-2s Orchard receiver of zeconnect's fixtures, on the main network.
const _payee =
    'u1xsr8tnx5d2ayfzgp09e0x9tt3cyepx3yzsx4nrvv0wezkj4puc9g88pfhq2tswlu779spkwke8vzja6ymgafpqe20uwd7fn8dyvq2hpp';
const _usdc = SwapPaymentSpec(
  zat: 718453,
  asset: 'eip155:8453/erc20:0x833589fcd6edb6e08f4c7c32d4f71b54bda02913',
  recipient: '0xf842d34A6Ee667a6aDa37791dCc030e6c0eC2Eb2',
  label: 'Ana',
  expires: 0, // TestApp gives it an end time
);
const _deposit = SwapDeposit(
  provider: 'near-intents',
  depositAddress: 't1ZGyMmS4GN1CmUixCXrKgpfB7RuUDGsrRe',
  reference: 'corr-1',
);

int _now() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

TestApp _app() => TestApp(
  ffi.MailboxRoute(
    relay: relay,
    ohttpRelay: ohttpRelay,
    keysHash: Uint8List.fromList([
      for (var i = 0; i < 64; i += 2)
        int.parse(keysHashHex.substring(i, i + 2), radix: 16),
    ]),
  ),
  _now,
);

/// The app's next event, or null: none waits, or the mailbox's answer was
/// lost and the next call asks again (CONNECT §3.1).
Future<Event?> _next(TestApp app) async {
  try {
    return await app.nextEvent(tries: 1);
  } on MailboxException catch (e) {
    logE2e('RESTORED app read lost: $e');
    return null;
  }
}

Future<File> _handover() async => File(
  '${(await getWalletSupportDirectory()).path}/zeconnect_restored_test.json',
);

ZeconnectHub _hub(WidgetTester tester) => ProviderScope.containerOf(
  tester.element(find.byType(ZcashWalletApp)),
).read(zeconnectHubProvider);

Finder _keyStarts(String prefix) => find.byWidgetPredicate((w) {
  final k = w.key;
  return k is ValueKey<String> && k.value.startsWith(prefix);
}, skipOffstage: false);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(initializeZcashWalletRuntime);

  testWidgets(
    'a restored request the rules now refuse is answered from the record',
    (tester) async {
      expect(keysHashHex.length, 64);
      expect(relay, startsWith('https://'));
      tolerateRenderOverflows();
      tolerateMissingZecIcon();
      final file = await _handover();
      if (file.existsSync()) {
        await _afterRestart(tester, file);
      } else {
        await _beforeRestart(tester, file);
      }
    },
    timeout: const Timeout(Duration(minutes: 10)),
  );
}

Future<void> _beforeRestart(WidgetTester tester, File file) async {
  await tester.pumpWidget(await buildBootstrappedZcashWalletApp());
  await createWalletWithPasscode(tester);
  expect(zeconnectAvailable, isTrue, reason: 'the native library loaded');
  final lib = ffi.buildInfo();
  logE2e(
    'RESTORED library devRelay=${lib.devRelay} '
    'debugAssertions=${lib.debugAssertions}',
  );
  await closeHomePrompts(tester);
  GoRouter.of(
    tester.element(find.byType(Scaffold).first),
  ).push('/connect-app');
  await waitKey(tester, 'zeconnect_offer_field');

  final app = _app();
  await tester.enterText(
    find.byKey(const Key('zeconnect_offer_field')),
    await app.offer(),
  );
  await tapKey(tester, 'zeconnect_paste_connect');
  var accepted = false;
  for (var i = 0; i < 240 && !accepted; i++) {
    accepted = await app.acceptMsg1();
    await tester.pump(const Duration(milliseconds: 250));
  }
  await waitKey(tester, 'zeconnect_code');
  expect(keyText(tester, 'zeconnect_code'), app.code);
  await tapKey(tester, 'zeconnect_confirm');
  await waitKey(tester, 'zeconnect_paired');
  logE2e('RESTORED paired');

  // From here this test reads the mailbox, so that every request is claimed
  // before the app could open its review.
  final hub = _hub(tester)..pause();
  final swaps = [for (var i = 0; i < 3; i++) await app.requestSwap(_usdc)];
  final pays = [
    for (var i = 0; i < 2; i++)
      await app.request([
        PaymentSpec(address: _payee, amountZat: 1000 + i, label: null),
      ]),
  ];
  for (final id in [...swaps, ...pays]) {
    expect(hub.claimReview(hexOf(id)), isTrue);
  }
  final c = hub.connector!;
  for (
    var i = 0;
    i < 120 && c.swapRequests.length + c.requests.length < 5;
    i++
  ) {
    await c.poll();
    await tester.pump(const Duration(milliseconds: 250));
  }
  expect((c.swapRequests.length, c.requests.length), (3, 2));
  // The second swap had begun signing; the third's record lost its deposit.
  await hub.records.put(
    swaps[1],
    const RequestRecord(RecordState.signing, deposit: _deposit),
  );
  expect(
    await c.markSigning(swaps[1]),
    isA<Done<void>>(),
  );
  await hub.records.put(swaps[2], const RequestRecord(RecordState.signing));

  // What an earlier version, with other rules, would have left saved.
  final secrets = AppSecretStrings();
  final j =
      jsonDecode(
            utf8.decode(
              base64Decode((await secrets.read(kZeconnectConnectorKey))!),
            ),
          )
          as Map<String, dynamic>;
  for (final r in j['swapRequests'] as List) {
    (r as Map)['recipient'] = 'has space';
  }
  final first = (j['requests'] as List).first as Map;
  ((first['payments'] as List).single as Map)['address'] = 'not-an-address';
  final changed = base64Encode(utf8.encode(jsonEncode(j)));
  await secrets.write(kZeconnectConnectorKey, changed);
  expect(await secrets.read(kZeconnectConnectorKey), changed);

  await file.writeAsString(
    jsonEncode({
      'app': base64Encode(app.session!.toBytes().bytes),
      'swaps': [for (final id in swaps) hexOf(id)],
      'pays': [for (final id in pays) hexOf(id)],
      'pid': pid,
    }),
    flush: true,
  );
  await stopWalletForProcessRestart();
  logE2e('RESTORED phase 1 done, pid $pid');
}

Future<void> _afterRestart(WidgetTester tester, File file) async {
  final saved = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
  expect(saved['pid'], isNot(pid), reason: 'a new process');
  final swaps = (saved['swaps'] as List).cast<String>();
  final pays = (saved['pays'] as List).cast<String>();
  await expectWalletKeptAcrossProcessRestart();
  await tester.pumpWidget(await buildBootstrappedZcashWalletApp());
  await enterPasscode(tester, mobileE2ePasscode);

  final app = _app()
    ..session = ffi.Session.fromBytes(
      ffi.SessionBytes(bytes: base64Decode(saved['app'] as String)),
    );
  final answers = <String, (ResultStatus, String, String)>{};
  var swapSeen = false;
  final end = DateTime.now().add(const Duration(seconds: 60));
  while (answers.length < 3 && DateTime.now().isBefore(end)) {
    switch (await _next(app)) {
      case final EventSwapPaymentResult e:
        answers[hexOf(e.result.requestId)] = (
          e.result.status,
          e.result.reason,
          e.result.depositAddress,
        );
      case final EventPaymentResult e:
        answers[hexOf(e.result.requestId)] = (
          e.result.status,
          e.result.reason,
          '',
        );
      case _:
    }
    swapSeen = swapSeen || _keyStarts('zeconnect_swap_').evaluate().isNotEmpty;
    await tester.pump(const Duration(milliseconds: 250));
  }
  logE2e('RESTORED answers ${answers.values.toList()}');
  expect(answers[swaps[0]], (ResultStatus.notBuilt, refusedSwapReason, ''));
  expect(answers[swaps[1]]?.$1, ResultStatus.builtUnsent);
  expect(answers[swaps[1]]?.$3, _deposit.depositAddress);
  expect(answers[pays[0]], (ResultStatus.notBuilt, refusedPayeeReason, ''));
  expect(answers.containsKey(swaps[2]), isFalse);

  // The one request that still passes opens its review by itself.
  final hub = _hub(tester);
  final review = _keyStarts('zeconnect_review_');
  await pumpUntil(
    tester,
    () => review.evaluate().isNotEmpty,
    description: 'the review of the payment that still passes',
    timeout: const Duration(minutes: 1),
  );
  expect(hub.connector!.requests.map((r) => r.requestIdHex), [pays[1]]);
  // The swap with no deposit on record is held, and shown nowhere.
  expect(
    hub.connector!.swapRequests.map((r) => (r.requestIdHex, r.refused)),
    [(swaps[2], true)],
  );
  expect(hub.swapRequests, isEmpty);
  Navigator.of(tester.element(review.first)).pop();
  await settle(tester, const Duration(seconds: 2));
  await closeHomePrompts(tester);
  GoRouter.of(
    tester.element(find.byType(Scaffold).first),
  ).push('/connect-app');
  await waitKey(tester, 'zeconnect_paired');
  await waitKey(tester, 'zeconnect_request_${pays[1]}');
  expect(swapSeen, isFalse);
  expect(_keyStarts('zeconnect_swap_'), findsNothing);
  expect(hub.nextUnsurfaced, isNull);
  logE2e('RESTORED phase 2 done, pid $pid');
  await hub.disconnect();
  await file.delete();
}
