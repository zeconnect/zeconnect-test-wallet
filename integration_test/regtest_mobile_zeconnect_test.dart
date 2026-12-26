// Mobile regtest E2E: Vizor pairs with an app over zeconnect, pays a
// two-payee request on its own review screen, declines one, refuses one it
// cannot pay, and answers status queries from its history. The app side is
// played through zeconnect's binding against a real mailbox; Vizor runs
// with the development regtest bridge (zeconnect_regtest.dart).
//
// Orchard construction needs NU6.3 (zakura-primitives), so the chain is the
// Ironwood regtest stack (scripts/ironwood-regtest/README.md) with NU6.3
// active; a rerun needs the previous run's change confirmed (mine.sh 10).
//
//   scripts/ironwood-regtest/up.sh
//   scripts/ironwood-regtest/fund-orchard.sh <ua> 1.25 10 1 1
//   scripts/ironwood-regtest/activate-ironwood.sh
//   zeconnect-mailbox 0.0.0.0:8797            # prints keys_hash <64 hex>
//   zeconnect-ohttp-relay 0.0.0.0:8798 http://127.0.0.1:8797/.well-known/ohttp-gateway
//   fvm flutter test integration_test/regtest_mobile_zeconnect_test.dart -d <device> \
//     --dart-define=VIZOR_FORM_FACTOR=mobile --dart-define=ZCASH_DEFAULT_NETWORK=regtest \
//     --dart-define=ZCASH_REGTEST_IRONWOOD_ACTIVATION_HEIGHT=500 \
//     --dart-define=ZCASH_E2E_LIGHTWALLETD_URL=http://127.0.0.1:19067 \
//     --dart-define=ZCASH_E2E_ZCASHD_RPC_URL=http://127.0.0.1:19232 \
//     --dart-define=VIZOR_ZECONNECT=true --dart-define=VIZOR_ZECONNECT_REGTEST_AS_TEST=true \
//     --dart-define=ZC_RELAY=http://127.0.0.1:8797 \
//     --dart-define=ZC_OHTTP_RELAY=http://127.0.0.1:8798/ --dart-define=ZC_KEYS_HASH=<64 hex> \
//     --dart-define=ZC_PAYEE_A=<ztestsapling…> --dart-define=ZC_PAYEE_B=<ztestsapling…> \
//     [--dart-define=ZC_SAPLING_PARAMS_DIR=<host dir with both .params files>]
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:integration_test/integration_test.dart';
import 'package:zcash_wallet/app.dart';
import 'package:zcash_wallet/src/core/storage/wallet_paths.dart';
import 'package:zcash_wallet/src/core/widgets/app_button.dart';
import 'package:zcash_wallet/src/providers/sync_provider.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_format.dart'
    show txidForDisplay;
import 'package:zcash_wallet/src/rust/api/sync.dart' as rust_sync;
import 'package:zeconnect_wallet/src/ffi/zeconnect_ffi.dart' as ffi;
import 'package:zeconnect_wallet/src/mailbox.dart' show Mailbox;
import 'package:zeconnect_wallet/zeconnect_wallet.dart' show hexOf;

import 'support/mobile_regtest_flow.dart';

const _mnemonic =
    'winter shiver fetch refuse absurd mail pistol eight market lounge manual '
    'roast miracle ethics found child scare curve congress renew salute pig '
    'better used';
const relay = String.fromEnvironment('ZC_RELAY');
const ohttpRelay = String.fromEnvironment('ZC_OHTTP_RELAY');
const keysHashHex = String.fromEnvironment('ZC_KEYS_HASH');
// A host directory holding sapling-spend.params and sapling-output.params,
// copied into the wallet's params directory so the send does not download
// them (the simulator reads host paths). Unset: Vizor downloads them.
const saplingParamsDir = String.fromEnvironment('ZC_SAPLING_PARAMS_DIR');
const payeeA = String.fromEnvironment('ZC_PAYEE_A');
const payeeB = String.fromEnvironment('ZC_PAYEE_B');
// A testnet Orchard unified address (zeconnect ffi `fixture_addresses`):
// valid for the core, not payable by the regtest bridge.
const orchardUa =
    'utest1dgxp9ecyjckf62qra442g6dhhsgn6eer85eje7d279zjnyawqmh8dp70lrx82advlw5es3d5c3meyh39rc50c55xyeh6clmugg5hgwga';

int now() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

/// The mailbox's `keys_hash`, 64 hex digits, as 32 bytes.
Uint8List _keysHash(String hex) {
  if (!RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(hex)) {
    throw StateError('ZC_KEYS_HASH must be the 64 hex digits the mailbox prints');
  }
  return Uint8List.fromList([
    for (var i = 0; i < 64; i += 2) int.parse(hex.substring(i, i + 2), radix: 16),
  ]);
}

final route = ffi.MailboxRoute(
  relay: relay,
  ohttpRelay: ohttpRelay,
  keysHash: _keysHash(keysHashHex),
);

class _App {
  late ffi.AppPairing pairing;
  late ffi.Session session;
  String? code;

  /// The mailbox through its Oblivious HTTP relay, as the wallet reaches it.
  final mailbox = Mailbox(route);

  Future<Uint8List?> get(Uint8List id) => mailbox.get(id);

  Future<void> put(Uint8List id, Uint8List f) => mailbox.put(id, f);

  Future<String> offer() async {
    pairing = ffi.AppPairing.create(
      route,
      const ffi.AppHello(
        appName: 'Splitz',
        maxZat: 2100000000000000,
        returnLink: null,
      ),
      now(),
      300,
    );
    final m0 = pairing.msg0();
    await put(m0.id, m0.frame);
    return pairing.offer().text;
  }

  Future<bool> acceptMsg1() async {
    final id = pairing.offer().msg1Id;
    final f = await get(id);
    if (f == null) return false;
    await mailbox.delete(id);
    final paired = pairing.onMsg1(ffi.Fetched(id: id, frame: f), now());
    session = pairing.session();
    code = paired.confirmationCode;
    expect(paired.wallet.walletName, 'Vizor');
    expect(paired.wallet.multiRecipient, isTrue);
    expect(paired.wallet.lifecycle, isTrue);
    await put(paired.msg2.id, paired.msg2.frame);
    return true;
  }

  Future<Uint8List> request(List<ffi.PaymentSpec> payments) async {
    final sent = session.requestPayment(payments, now() + 3600);
    await put(sent.outgoing.id, sent.outgoing.frame);
    return sent.requestId;
  }

  /// The next event, pumping [tester] while waiting.
  Future<ffi.Event> next(WidgetTester tester, {int seconds = 120}) async {
    for (var i = 0; i < seconds * 4; i++) {
      for (final id in session.pollIds(4).ids) {
        final f = await get(id);
        if (f == null) continue;
        final ev = session.receive(ffi.Fetched(id: id, frame: f));
        await mailbox.delete(id);
        if (ev is ffi.EventRekeyed) {
          if (ev.reply != null) await put(ev.reply!.id, ev.reply!.frame);
          continue;
        }
        if (ev is ffi.EventPairingConfirmed) continue;
        return ev;
      }
      await tester.pump(const Duration(milliseconds: 250));
    }
    fail('no event from the wallet in $seconds s');
  }

  Future<ffi.RequestStatusAnswer> requestStatus(
    WidgetTester tester,
    Uint8List id,
  ) async {
    final q = session.queryRequestStatus(ffi.RequestId(requestId: id));
    await put(q.outgoing.id, q.outgoing.frame);
    final ev = await next(tester);
    return (ev as ffi.EventRequestStatus).answer;
  }

  Future<List<ffi.TxStatus>> txStatus(
    WidgetTester tester,
    List<Uint8List> ids,
  ) async {
    final q = session.queryTxStatus(ffi.TxIds(txids: ids));
    await put(q.outgoing.id, q.outgoing.frame);
    final ev = await next(tester);
    return (ev as ffi.EventTxStatus).answer.entries;
  }
}

Future<void> waitKey(WidgetTester tester, String key, {int seconds = 120}) =>
    pumpUntil(
      tester,
      () => find.byKey(Key(key)).evaluate().isNotEmpty,
      description: key,
      timeout: Duration(seconds: seconds),
    );

String keyText(WidgetTester tester, String key) =>
    (tester.widget(find.byKey(Key(key))) as Text).data!;

/// `assets/icons/desktop/` is left out of iOS and Android bundles
/// (pubspec.yaml), while `ReviewZecCoinImage` (send_review_layout.dart),
/// which the request review shows per payee, loads its ZEC icon from there.
/// That one asset failing is logged; any other error still fails the test.
void tolerateMissingZecIcon() {
  const missing = 'Unable to load asset: "assets/icons/desktop/network_zec.png"';
  final next = FlutterError.onError;
  FlutterError.onError = (details) {
    if (details.exception.toString().contains(missing)) {
      logE2e('tolerated: $missing');
      return;
    }
    next?.call(details);
  };
}

/// Closes the prompts Vizor's home shows over a fresh wallet, the way a
/// person declines them: "Later" on keep-awake, and the Ironwood
/// announcement dismissed (which records it as seen). Done once no prompt
/// has shown for 3 s.
Future<void> closeHomePrompts(WidgetTester tester) async {
  final later = find
      .byKey(const ValueKey('mobile_sync_keep_awake_prompt_later'))
      .hitTestable();
  final announcement = find.byKey(
    const ValueKey('mobile_ironwood_announcement_sheet'),
  );
  final end = DateTime.now().add(const Duration(seconds: 60));
  var quietSince = DateTime.now();
  while (DateTime.now().isBefore(end)) {
    await tester.pump(const Duration(milliseconds: 250));
    if (tester.any(later)) {
      await tester.tap(later.first);
      logE2e('zeconnect: keep-awake prompt: Later');
      quietSince = DateTime.now();
    } else if (tester.any(announcement) &&
        ModalRoute.of(tester.element(announcement.first))?.isCurrent == true) {
      Navigator.of(tester.element(announcement.first)).pop();
      logE2e('zeconnect: Ironwood announcement dismissed');
      quietSince = DateTime.now();
    } else if (!tester.any(announcement) &&
        DateTime.now().difference(quietSince) > const Duration(seconds: 3)) {
      return;
    }
  }
  fail('home prompts did not close');
}

/// Taps [key] once it receives pointer events; fails naming any prompt
/// sheet that covers it.
Future<void> tapKey(WidgetTester tester, String key) async {
  await tester.ensureVisible(find.byKey(Key(key)));
  await tester.pump();
  final target = find.byKey(Key(key)).hitTestable();
  try {
    await pumpUntil(
      tester,
      () => tester.any(target),
      description: '$key to be tappable',
      timeout: const Duration(seconds: 30),
    );
  } on TestFailure {
    final covering = [
      for (final k in const [
        'mobile_ironwood_announcement_sheet',
        'mobile_sync_keep_awake_prompt_sheet',
        'mobile_home_migration_attention_host',
        'ironwood_migration_announcement_overlay',
      ])
        if (tester.any(find.byKey(ValueKey(k)))) k,
    ];
    logE2e('zeconnect: $key covered; prompts shown: $covering, '
        'barriers: ${find.byType(ModalBarrier).evaluate().length}');
    rethrow;
  }
  // A button that pays or pairs waits before it takes a tap.
  await pumpUntil(
    tester,
    () => switch (tester.widget(find.byKey(Key(key)))) {
      AppButton(:final onPressed) => onPressed != null,
      _ => true,
    },
    description: '$key to take taps',
    timeout: const Duration(seconds: 30),
  );
  await tester.tap(target);
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(initializeZcashWalletRuntime);

  testWidgets('pairs with an app and settles its requests', (tester) async {
    expect(relay, isNotEmpty);
    expect(payeeA, startsWith('ztestsapling1'));
    expect(payeeB, startsWith('ztestsapling1'));
    tolerateRenderOverflows();
    tolerateMissingZecIcon();
    addTearDown(cleanupE2eWalletState);
    await cleanupE2eWalletState();
    await tester.pumpWidget(await buildBootstrappedZcashWalletApp());
    await importWalletViaPaste(
      tester,
      mnemonic: _mnemonic,
      birthdayHeight: 1,
      isFirstWallet: true,
    );
    // Funded with 1.25 once per chain; an earlier run spent part of it.
    final container = ProviderScope.containerOf(
      tester.element(find.byType(ZcashWalletApp)),
    );
    await pumpUntil(
      tester,
      () {
        final sync = container.read(syncProvider).value;
        return sync?.isSyncComplete == true &&
            sync?.isSyncing == false &&
            sync!.spendableBalance >= BigInt.from(35000000);
      },
      description: 'spendable balance for the request',
      timeout: const Duration(minutes: 4),
    );

    if (saplingParamsDir.isNotEmpty) {
      final dst = Directory('${(await getWalletSupportDirectory()).path}/sapling_params');
      await dst.create(recursive: true);
      for (final f in ['sapling-spend.params', 'sapling-output.params']) {
        await File('$saplingParamsDir/$f').copy('${dst.path}/$f');
      }
      logE2e('zeconnect: sapling params copied from $saplingParamsDir');
    }

    await closeHomePrompts(tester);

    GoRouter.of(
      tester.element(find.byType(Scaffold).first),
    ).push('/connect-app');
    await waitKey(tester, 'zeconnect_offer_field');

    // ---- M2: pair, compare codes, confirm.
    final app = _App();
    await tester.enterText(
      find.byKey(const Key('zeconnect_offer_field')),
      await app.offer(),
    );
    await tapKey(tester, 'zeconnect_paste_connect');
    for (var i = 0; i < 240 && !await app.acceptMsg1(); i++) {
      await tester.pump(const Duration(milliseconds: 250));
    }
    await waitKey(tester, 'zeconnect_code');
    expect(keyText(tester, 'zeconnect_code'), app.code);
    logE2e('zeconnect: codes match ${app.code}');
    await tapKey(tester, 'zeconnect_confirm');
    await waitKey(tester, 'zeconnect_paired');

    // ---- M3: a two-payee request, approved on Vizor's screen.
    final r1 = await app.request(const [
      ffi.PaymentSpec(address: payeeA, amountZat: 10000000, label: 'Asha'),
      ffi.PaymentSpec(address: payeeB, amountZat: 20000000, label: 'Ben'),
    ]);
    await openRequestReview(tester, idHex: hexOf(r1));
    await waitKey(tester, 'zeconnect_fee', seconds: 180);
    logE2e('zeconnect: ${keyText(tester, 'zeconnect_fee')}');
    await tapKey(tester, 'zeconnect_approve');
    await waitKey(tester, 'zeconnect_answer', seconds: 300);
    logE2e('zeconnect: ${keyText(tester, 'zeconnect_answer')}');
    final res1 = (await app.next(tester)) as ffi.EventPaymentResult;
    expect(res1.result.status, ffi.ResultStatus.broadcast);
    final txid = res1.result.txid;
    logE2e('zeconnect: broadcast txid ${hexOf(txid)}');

    // The id the app holds is the explorer-order id of a transaction in
    // Vizor's history (which keeps digest order).
    final history = await rust_sync.getTransactionHistory(
      dbPath: await getWalletDbPath(),
      network: 'regtest',
      accountUuid: await accountUuidAtOrder(0),
    );
    expect(
      history.map((t) => txidForDisplay(t.txidHex)),
      contains(hexOf(txid)),
    );

    // ---- M4: status from Vizor's own history.
    final before = await app.requestStatus(tester, r1);
    logE2e('zeconnect: request status before mining ${before.state}');
    expect(before.state, ffi.RequestState.broadcast);
    await mineRegtestBlocks(1);
    final stranger = Uint8List(32)..[31] = 9;
    ffi.RequestStatusAnswer? mined;
    List<ffi.TxStatus>? txs;
    for (var i = 0; i < 40; i++) {
      await tester.pump(const Duration(seconds: 3));
      final s = await app.requestStatus(tester, r1);
      final t = await app.txStatus(tester, [txid, stranger]);
      logE2e('zeconnect: poll ${s.state} ${t.map((e) => e.state).toList()}');
      if (s.state == ffi.RequestState.mined &&
          t[0].state == ffi.TxState.mined &&
          t[1].state != ffi.TxState.unread) {
        mined = s;
        txs = t;
        break;
      }
    }
    expect(mined, isNotNull, reason: 'request never reported mined');
    expect(mined!.height, greaterThan(0));
    expect(hexOf(mined.txid), hexOf(txid));
    expect(txs![0].height, mined.height);
    expect(txs[0].receivedZat, 0); // a send of this account brings it nothing
    expect(txs[1].state, ffi.TxState.absent);
    logE2e('zeconnect: mined at ${mined.height}; stranger ${txs[1].state}');

    // ---- Declined.
    final r2 = await app.request(const [
      ffi.PaymentSpec(address: payeeA, amountZat: 1000, label: null),
    ]);
    await tapKeyWhenShown(tester, 'zeconnect_request_${hexOf(r2)}', back: true);
    await waitKey(tester, 'zeconnect_decline', seconds: 180);
    await tapKey(tester, 'zeconnect_decline');
    final res2 = (await app.next(tester)) as ffi.EventPaymentResult;
    expect(res2.result.status, ffi.ResultStatus.declined);

    // ---- Not payable here: refused before anything is built.
    final r3 = await app.request(const [
      ffi.PaymentSpec(address: orchardUa, amountZat: 1000, label: 'Cleo'),
    ]);
    await tapKeyWhenShown(tester, 'zeconnect_request_${hexOf(r3)}', back: true);
    await waitKey(tester, 'zeconnect_cannot', seconds: 120);
    await tapKey(tester, 'zeconnect_not_built');
    final res3 = (await app.next(tester)) as ffi.EventPaymentResult;
    expect(res3.result.status, ffi.ResultStatus.notBuilt);
    logE2e('zeconnect: notBuilt reason "${res3.result.reason}"');
  }, timeout: const Timeout(Duration(minutes: 20)));
}

/// Leaves an answered review if one is open, then opens the review of the
/// request whose row key is [key] (`zeconnect_request_<id>`).
Future<void> tapKeyWhenShown(
  WidgetTester tester,
  String key, {
  bool back = false,
}) async {
  final answer = find.byKey(const Key('zeconnect_answer'));
  if (back && answer.evaluate().isNotEmpty) {
    // The answer's own route is popped: the screen under it keeps its Back
    // control in the tree, and pageBack() refuses two.
    await Navigator.of(tester.element(answer.first)).maybePop();
    await tester.pump(const Duration(milliseconds: 500));
  }
  await openRequestReview(
    tester,
    idHex: key.substring('zeconnect_request_'.length),
  );
}

/// Waits for the review of request [idHex] (any payment request when
/// null). Vizor opens it by itself when the request arrives; the request's
/// row in Connect an app is tapped only when no review opened.
Future<void> openRequestReview(
  WidgetTester tester, {
  String? idHex,
  int seconds = 120,
}) async {
  Finder byPrefix(String prefix) => find.byWidgetPredicate(
    (w) =>
        w.key is ValueKey<String> &&
        (w.key! as ValueKey<String>).value.startsWith(prefix),
  );
  final review = byPrefix('zeconnect_review_${idHex ?? ''}');
  final row = byPrefix('zeconnect_request_${idHex ?? ''}');
  await pumpUntil(
    tester,
    () => review.evaluate().isNotEmpty || row.evaluate().isNotEmpty,
    description: 'request ${idHex ?? ''}',
    timeout: Duration(seconds: seconds),
  );
  if (review.evaluate().isEmpty) {
    // The row and the review open from the same fetch: give the review a
    // moment before tapping the row.
    await tester.pump(const Duration(seconds: 1));
  }
  if (review.evaluate().isEmpty) {
    await tester.ensureVisible(row.first);
    await tester.pump();
    await tester.tap(row.first);
  }
  await pumpUntil(
    tester,
    () => review.evaluate().isNotEmpty,
    description: 'review ${idHex ?? ''}',
    timeout: const Duration(seconds: 30),
  );
}
