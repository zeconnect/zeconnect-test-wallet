// The payment review screen in Vizor's review widgets: every payee, the
// fee and the total, and the two actions. The proposal and the broadcast
// leg are the screen's ZeconnectPayDeps seam; the answers go through the
// hub.
//
// The group "over the core and a mailbox" plays the app side through the
// package's binding against a real mailbox, as zeconnect_hub_test does:
//
//   fvm flutter test test/features/zeconnect/zeconnect_review_screen_test.dart \
//     --dart-define=VIZOR_ZECONNECT=true --dart-define=ZC=<zeconnect checkout>
import 'dart:convert' show utf8;
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:zcash_wallet/src/core/layout/mobile/mobile_top_nav.dart';
import 'package:zcash_wallet/src/core/config/rpc_endpoint_config.dart';
import 'package:zcash_wallet/src/core/l10n/app_language.dart';
import 'package:zcash_wallet/src/core/l10n/l10n.dart';
import 'package:zcash_wallet/src/core/theme/app_theme.dart';
import 'package:zcash_wallet/src/core/widgets/app_button.dart';
import 'package:zcash_wallet/src/core/widgets/mobile/mobile_address_verify_sheet.dart';
import 'package:zcash_wallet/src/core/widgets/mobile/mobile_transaction_progress_screen.dart';
import 'package:zcash_wallet/src/core/widgets/review_wrap_card.dart';
import 'package:zcash_wallet/src/features/send/widgets/send_review_layout.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_widgets.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_hub.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_logic.dart'
    show PayEnd, ReviewPayment, isShownText;
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_native.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_pay.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_screen.dart';
import 'package:zcash_wallet/src/providers/rpc_endpoint_provider.dart';
import 'package:zcash_wallet/src/rust/api/sync.dart' as rust_sync;
import 'package:zeconnect_wallet/src/ffi/zeconnect_ffi.dart' as ffi;
import 'package:zeconnect_wallet/src/mailbox.dart' show Mailbox;
import 'package:zeconnect_wallet/testing.dart' show TestMailbox, startTestMailbox;
import 'package:zeconnect_wallet/zeconnect_wallet.dart'
    hide PreparedPayment;

import '../../figma_compare/figma_compare_font_loader.dart';

import '../../support/direct_mailbox_client.dart';
import '../../support/test_l10n.dart';
import 'support/consent.dart';

const zc = String.fromEnvironment('ZC');

/// Where the capture group writes its PNGs; skipped without it.
const captureDir = String.fromEnvironment('ZECONNECT_CAPTURE_DIR');

// The directory listens on port, its Oblivious HTTP relay on port + 1.
const port = 18765;

// Test-network addresses (zeconnect ffi `fixture_addresses`).
const orchardUa2 =
    'utest1dgxp9ecyjckf62qra442g6dhhsgn6eer85eje7d279zjnyawqmh8dp70lrx82advlw5es3d5c3meyh39rc50c55xyeh6clmugg5hgwga';
const orchardSaplingUa4 =
    'utest1ynl5yltk5cqjkpvxly9539zpe9ljv96zy8d9ghz7hyh6tjsqplrzssp8e0np9fpwfjkkfrz762rh3ym3plk54qw8nadt7axhq3ydqzkpepys6sfx4zhlacjay0aheg8y509ms9qfgukm53chhzely846cas4k2q2u4gguyvuluujr3g7';

const p2pkh = 'tmBGbGFCAGzzZKynp1TD1xVFnmLthXdapG6';

int now() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

class _Rpc extends RpcEndpointNotifier {
  @override
  RpcEndpointConfig build() =>
      const RpcEndpointConfig(networkName: 'test', lightwalletdUrl: 'https://rpc.example:443');
}

class _Secrets implements SecretStrings {
  final m = <String, String>{};
  @override
  Future<String?> read(String key) async => m[key];
  @override
  Future<void> write(String key, String value) async => m[key] = value;
  @override
  Future<void> delete(String key) async => m.remove(key);
}

IncomingRequest fixtureRequest() => IncomingRequest(
  Uint8List(16)..[0] = 3,
  'zcash:?address=$orchardUa2&amount=0.001&address.1=$orchardSaplingUa4&amount.1=0.002',
  const [
    CheckedPayment(address: orchardUa2, amountZat: 100000, label: 'Asha', memo: null, message: null),
    CheckedPayment(address: orchardSaplingUa4, amountZat: 200000, label: null, memo: null, message: null),
  ],
);

PreparedPayment prepared(IncomingRequest r, {List<ReviewPayment>? payments}) => PreparedPayment(
  request: r,
  payments: payments ??
      [
        for (final p in r.payments)
          ReviewPayment(address: p.address, amountZat: p.amountZat, label: p.label),
      ],
  accountUuid: 'acct-1',
  sendFlowId: 'zeconnect-test',
  proposal: rust_sync.ProposalResult(
    proposalId: BigInt.from(7),
    needsSaplingParams: false,
    feeZatoshi: BigInt.from(15000),
  ),
);

/// What the screen asked of its seam.
class Calls {
  final released = <PreparedPayment>[];
  final paid = <(ZeconnectHub, PreparedPayment)>[];
}

ZeconnectPayDeps seam(
  Calls calls, {
  PreparedPayment? Function(IncomingRequest r)? prepare,
  String? cannot,
  Answer pays = const BuiltUnsent(reason: 'not modelled.'),
}) => ZeconnectPayDeps(
  prepare: (ref, hub, r) async => (prepare?.call(r), cannot),
  release: (ref, p) async => calls.released.add(p),
  pay: (ref, hub, p) async {
    calls.paid.add((hub, p));
    return PayEnd(pays);
  },
);

Widget host(
  ProviderContainer c,
  Widget screen, {
  Brightness b = Brightness.light,
  GlobalKey<NavigatorState>? navigator,
}) =>
    UncontrolledProviderScope(
      container: c,
      child: MaterialApp(
        navigatorKey: navigator,
        debugShowCheckedModeBanner: false,
        // As the app's MaterialApp: Vizor's address sheet reads its strings.
        localizationsDelegates: appLocalizationsDelegates,
        theme: ThemeData(brightness: b),
        builder: (context, child) => AppTheme(
          data: b == Brightness.dark ? AppThemeData.dark : AppThemeData.light,
          child: child!,
        ),
        home: screen,
      ),
    );

Future<void> settle(WidgetTester t, Finder until) async {
  for (var i = 0; i < 40 && until.evaluate().isEmpty; i++) {
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await t.pump(const Duration(milliseconds: 50));
  }
}

String textOf(WidgetTester t, String key) => (t.widget(find.byKey(Key(key))) as Text).data!;

void tallView(WidgetTester t) {
  t.view.physicalSize = const Size(430, 1800);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
}

ProviderContainer container() {
  final c = ProviderContainer(overrides: [rpcEndpointProvider.overrideWith(_Rpc.new)]);
  addTearDown(c.dispose);
  return c;
}

void main() {
  group('review screen', () {
    testWidgets('shows every payee, the fee and the total in Vizor review widgets',
        (t) async {
      tallView(t);
      final c = container();
      await t.pumpWidget(host(
          c, ZeconnectReviewScreen(request: fixtureRequest(), deps: seam(Calls(), prepare: prepared))));
      await settle(t, find.byKey(const Key('zeconnect_fee')));

      expect(find.byType(SendReviewContentColumn), findsOneWidget);
      expect(find.text('Review payment'), findsOneWidget);
      // The send flow's top bar and title (MobileTopNav.back, 'Review Send').
      expect(find.descendant(of: find.byType(MobileTopNav), matching: find.text('Review Send')), findsOneWidget);
      // One recipient section per payee, each with its amount and payee.
      expect(find.byType(SendReviewInfoSection), findsNWidgets(2));
      expect(find.byType(ReviewFitRow), findsNWidgets(4));
      for (final (i, amount, to) in [
        (0, '0.001 ZEC', 'Asha'),
        (1, '0.002 ZEC', '${orchardSaplingUa4.substring(0, 20)}…'),
      ]) {
        final payee = find.byKey(Key('zeconnect_payee_$i'));
        expect(find.descendant(of: payee, matching: find.text(amount)), findsOneWidget);
        expect(find.descendant(of: payee, matching: find.textContaining(to)), findsWidgets);
        expect(find.byKey(Key('zeconnect_full_address_$i')), findsOneWidget);
      }
      // The app's label is beside the address, never instead of it, and the address keeps the 20 characters of ZIP 316.
      final named = fixtureRequest().payments.first.address;
      expect(find.text('${named.substring(0, 20)}… · named by The app'), findsOneWidget);

      final card = find.byType(ReviewWrapCard);
      expect(card, findsOneWidget);
      expect(find.descendant(of: card, matching: find.byKey(const Key('zeconnect_fee'))), findsOneWidget);
      expect(find.descendant(of: card, matching: find.byKey(const Key('zeconnect_total'))), findsOneWidget);
      expect(textOf(t, 'zeconnect_fee'), '0.00015 ZEC');
      expect(textOf(t, 'zeconnect_total'), '0.00315 ZEC');

      await armed(t, 'zeconnect_approve');
      final approve = t.widget<AppButton>(find.byKey(const Key('zeconnect_approve')));
      expect(approve.variant, AppButtonVariant.primary);
      expect(approve.onPressed, isNotNull);
      final decline = t.widget<AppButton>(find.byKey(const Key('zeconnect_decline')));
      expect(decline.variant, AppButtonVariant.ghost);
      expect(decline.onPressed, isNotNull);
      expect(find.byKey(const Key('zeconnect_not_built')), findsNothing);
      expect(t.takeException(), isNull);
    });

    testWidgets('while the fee is worked out, neither button shows', (t) async {
      tallView(t);
      final c = container();
      await t.pumpWidget(host(
          c, ZeconnectReviewScreen(request: fixtureRequest(), deps: seam(Calls(), prepare: prepared))));
      // The seam's future has not run: the screen is still preparing.
      expect(find.byKey(const Key('zeconnect_fee')), findsNothing);
      expect(find.byKey(const Key('zeconnect_approve')), findsNothing);
      expect(find.text('Working out the fee…'), findsOneWidget);
      expect(find.byKey(const Key('zeconnect_decline')), findsNothing);
      expect(find.byKey(const Key('zeconnect_not_built')), findsNothing);
      await settle(t, find.byKey(const Key('zeconnect_fee')));
      expect(find.byKey(const Key('zeconnect_approve')), findsOneWidget);
      expect(find.byKey(const Key('zeconnect_decline')), findsOneWidget);
    });

    testWidgets('the full address opens in Vizor\'s address sheet', (t) async {
      tallView(t);
      final c = container();
      await t.pumpWidget(host(
          c, ZeconnectReviewScreen(request: fixtureRequest(), deps: seam(Calls(), prepare: prepared))));
      await settle(t, find.byKey(const Key('zeconnect_fee')));
      await t.tap(find.byKey(const Key('zeconnect_full_address_1')));
      await t.pumpAndSettle();
      final sheet = t.widget<MobileAddressVerifySheet>(find.byType(MobileAddressVerifySheet));
      expect(sheet.address, orchardSaplingUa4);
      expect(sheet.title, 'Payee 2');
    });

    testWidgets('approve pays the prepared proposal once, then shows Vizor\'s status', (t) async {
      tallView(t);
      final c = container();
      final calls = Calls();
      final txid = Uint8List(32)
        ..[0] = 0xab
        ..[31] = 0x01;
      PreparedPayment? made;
      // Pushed over another page, as the connect screen opens it.
      final nav = GlobalKey<NavigatorState>();
      await t.pumpWidget(host(c, const SizedBox(), navigator: nav));
      nav.currentState!.push(MaterialPageRoute<void>(
        builder: (_) => ZeconnectReviewScreen(
          request: fixtureRequest(),
          deps: seam(calls, prepare: (r) => made = prepared(r), pays: Broadcast(txid)),
        ),
      ));
      await t.pumpAndSettle();
      await settle(t, find.byKey(const Key('zeconnect_fee')));
      await tapConsent(t, 'zeconnect_approve');
      await t.pump();
      // A second tap a frame later finds no approve to press.
      expect(find.byKey(const Key('zeconnect_approve')), findsNothing);
      await settle(t, find.byKey(const Key('zeconnect_answer')));

      expect(calls.paid, hasLength(1));
      expect(calls.paid.single.$1, same(c.read(zeconnectHubProvider)));
      expect(calls.paid.single.$2, same(made));
      expect(calls.released, isEmpty);
      final status =
          t.widget<MobileTransactionProgressScreen>(find.byType(MobileTransactionProgressScreen));
      expect(status.phase, MobileTransactionProgressPhase.succeeded);
      expect(status.title, 'Sent!');
      // The device tests read the txid back from this text.
      expect(textOf(t, 'zeconnect_answer'), 'Sent. Transaction ${hexOf(txid)}');
      expect(find.byTooltip('Back'), findsOneWidget);
      await t.tap(find.byKey(const Key('zeconnect_done')));
      await t.pumpAndSettle();
      expect(find.byType(ZeconnectReviewScreen), findsNothing);
      // Answered: leaving releases nothing.
      expect(calls.released, isEmpty);
    });

    testWidgets('Done after sending goes to Vizor home, not back to Connect an app', (t) async {
      tallView(t);
      final c = container();
      final calls = Calls();
      final txid = Uint8List(32)..[0] = 0x0a;
      final nav = GlobalKey<NavigatorState>();
      final router = GoRouter(
        navigatorKey: nav,
        initialLocation: '/connect',
        routes: [
          GoRoute(path: '/home', builder: (_, _) => const Text('HOME')),
          GoRoute(path: '/connect', builder: (_, _) => const Text('CONNECT')),
        ],
      );
      addTearDown(router.dispose);
      await t.pumpWidget(UncontrolledProviderScope(
        container: c,
        child: MaterialApp.router(
          routerConfig: router,
          localizationsDelegates: appLocalizationsDelegates,
          builder: (context, child) => AppTheme(data: AppThemeData.light, child: child!),
        ),
      ));
      nav.currentState!.push(MaterialPageRoute<void>(
        builder: (_) => ZeconnectReviewScreen(
          request: fixtureRequest(),
          deps: seam(calls, prepare: prepared, pays: Broadcast(txid)),
        ),
      ));
      await t.pumpAndSettle();
      await settle(t, find.byKey(const Key('zeconnect_fee')));
      await tapConsent(t, 'zeconnect_approve');
      await settle(t, find.byKey(const Key('zeconnect_answer')));
      await t.tap(find.byKey(const Key('zeconnect_done')));
      await t.pumpAndSettle();
      expect(find.byType(ZeconnectReviewScreen), findsNothing);
      expect(find.text('HOME'), findsOneWidget);
      expect(find.text('CONNECT'), findsNothing);
    });

    testWidgets('Done after sending leaves the review when it was opened over Vizor home', (t) async {
      tallView(t);
      final c = container();
      final calls = Calls();
      final txid = Uint8List(32)..[0] = 0x0a;
      final nav = GlobalKey<NavigatorState>();
      final router = GoRouter(
        navigatorKey: nav,
        initialLocation: '/home',
        routes: [
          GoRoute(path: '/home', builder: (_, _) => const Text('HOME')),
          GoRoute(path: '/connect', builder: (_, _) => const Text('CONNECT')),
        ],
      );
      addTearDown(router.dispose);
      await t.pumpWidget(UncontrolledProviderScope(
        container: c,
        child: MaterialApp.router(
          routerConfig: router,
          localizationsDelegates: appLocalizationsDelegates,
          builder: (context, child) => AppTheme(data: AppThemeData.light, child: child!),
        ),
      ));
      nav.currentState!.push(MaterialPageRoute<void>(
        builder: (_) => ZeconnectReviewScreen(
          request: fixtureRequest(),
          deps: seam(calls, prepare: prepared, pays: Broadcast(txid)),
        ),
      ));
      await t.pumpAndSettle();
      await settle(t, find.byKey(const Key('zeconnect_fee')));
      await tapConsent(t, 'zeconnect_approve');
      await settle(t, find.byKey(const Key('zeconnect_answer')));
      await t.tap(find.byKey(const Key('zeconnect_done')));
      await t.pumpAndSettle();
      expect(find.byType(ZeconnectReviewScreen), findsNothing);
      expect(find.text('HOME'), findsOneWidget);
      expect(find.text('CONNECT'), findsNothing);
    });

    testWidgets('built but unsent keeps the txid and the do-not-pay-again line', (t) async {
      tallView(t);
      final c = container();
      final txid = Uint8List(32)..[5] = 9;
      await t.pumpWidget(host(
        c,
        ZeconnectReviewScreen(
          request: fixtureRequest(),
          deps: seam(Calls(),
              prepare: prepared, pays: BuiltUnsent(txid: txid, reason: 'The relay timed out.')),
        ),
      ));
      await settle(t, find.byKey(const Key('zeconnect_fee')));
      await tapConsent(t, 'zeconnect_approve');
      await settle(t, find.byKey(const Key('zeconnect_answer')));
      final status =
          t.widget<MobileTransactionProgressScreen>(find.byType(MobileTransactionProgressScreen));
      expect(status.phase, MobileTransactionProgressPhase.pending);
      expect(status.title, 'Not confirmed sent');
      expect(
        textOf(t, 'zeconnect_answer'),
        'Built but not confirmed sent (${hexOf(txid)}). The relay timed out. '
        "Don't pay this again until Activity shows how it went.",
      );
    });

    testWidgets('a request it cannot pay offers cancel and try again, never approve', (t) async {
      tallView(t);
      final c = container();
      await t.pumpWidget(host(
          c,
          ZeconnectReviewScreen(
            request: fixtureRequest(),
            deps: seam(Calls(), cannot: 'Insufficient balance.'),
          )));
      await settle(t, find.byKey(const Key('zeconnect_cannot')));
      expect(find.byType(ReviewNote), findsOneWidget);
      expect(
          textOf(t, 'zeconnect_cannot'),
          'The test wallet cannot pay this request: Insufficient balance.\n\n'
          'If your coins just arrived, wait a few minutes and try again.');
      expect(find.byKey(const Key('zeconnect_approve')), findsNothing);
      expect(find.byKey(const Key('zeconnect_fee')), findsNothing);
      expect(find.byType(SendReviewInfoSection), findsNWidgets(2));
      await armed(t, 'zeconnect_retry');
      expect(find.text('Cancel payment'), findsOneWidget);
      expect(find.byKey(const Key('zeconnect_not_built')), findsOneWidget);
      expect(find.byKey(const Key('zeconnect_decline')), findsNothing);
      expect(t.takeException(), isNull);
    });

    testWidgets('try again prepares afresh, and offers approve once it can pay', (t) async {
      tallView(t);
      final c = container();
      final calls = Calls();
      var asked = 0;
      await t.pumpWidget(host(
          c,
          ZeconnectReviewScreen(
            request: fixtureRequest(),
            deps: ZeconnectPayDeps(
              prepare: (ref, hub, r) async => switch (++asked) {
                1 => (null, 'Insufficient balance (have 0).'),
                2 => (null, 'The network did not answer.'),
                _ => (prepared(r), null),
              },
              release: (ref, p) async => calls.released.add(p),
              pay: (ref, hub, p) async {
                calls.paid.add((hub, p));
                return const PayEnd(BuiltUnsent(reason: 'not modelled.'));
              },
            ),
          )));
      await settle(t, find.byKey(const Key('zeconnect_retry')));
      await tapConsent(t, 'zeconnect_retry');
      await settle(t, find.textContaining('The network did not answer.'));
      expect(asked, 2);
      // Another reason carries no word about coins that just arrived.
      expect(textOf(t, 'zeconnect_cannot'),
          'The test wallet cannot pay this request: The network did not answer.');
      await tapConsent(t, 'zeconnect_retry');
      await settle(t, find.byKey(const Key('zeconnect_approve')));
      expect(asked, 3);
      expect(find.byKey(const Key('zeconnect_cannot')), findsNothing);
      expect(find.byKey(const Key('zeconnect_retry')), findsNothing);
      expect(find.byKey(const Key('zeconnect_not_built')), findsNothing);
      expect(find.byKey(const Key('zeconnect_decline')), findsOneWidget);
      // Approve stands where Try again stood, and waits before it takes a tap.
      await t.tap(find.byKey(const Key('zeconnect_approve')), warnIfMissed: false);
      await t.pump();
      expect(calls.paid, isEmpty);
      expect(calls.released, isEmpty);
      await tapConsent(t, 'zeconnect_approve');
      await t.pump();
      expect(calls.paid, hasLength(1));
      expect(t.takeException(), isNull);
    });

    testWidgets('a payment shows its whole memo and message; one without shows neither', (t) async {
      tallView(t);
      final c = container();
      final memo = 'Row 1\nRow 2: ${'long ' * 80}end';
      const message = 'For lunch on Friday, 점심';
      await t.pumpWidget(host(
        c,
        ZeconnectReviewScreen(
          request: fixtureRequest(),
          deps: seam(Calls(), prepare: (r) => prepared(r, payments: [
                const ReviewPayment(address: orchardUa2, amountZat: 100000, label: 'Asha'),
                ReviewPayment(address: orchardSaplingUa4, amountZat: 200000, memo: memo, message: message),
              ])),
        ),
      ));
      // Not on screen before the proposal; neither is Approve.
      expect(find.byKey(const Key('zeconnect_memo_1')), findsNothing);
      expect(find.byKey(const Key('zeconnect_approve')), findsNothing);
      await settle(t, find.byKey(const Key('zeconnect_fee')));
      final shown = t.widget<SelectableText>(find.byKey(const Key('zeconnect_memo_1')));
      expect((shown.data, shown.maxLines), (memo, null));
      expect(t.widget<SelectableText>(find.byKey(const Key('zeconnect_message_1'))).data, message);
      expect(find.text(testL10n.zeconnectMemoToPayee), findsOneWidget);
      expect(find.text(testL10n.zeconnectMessageToPayer), findsOneWidget);
      expect(find.byKey(const Key('zeconnect_memo_0')), findsNothing);
      expect(find.byKey(const Key('zeconnect_message_0')), findsNothing);
      expect(t.takeException(), isNull);
    });

    testWidgets('a transparent payee says it is public, before and after the proposal', (t) async {
      tallView(t);
      final c = container();
      final request = IncomingRequest(
        Uint8List(16)..[0] = 4,
        'zcash:?address=$orchardUa2&amount=0.001&address.1=$p2pkh&amount.1=0.002',
        const [
          CheckedPayment(address: orchardUa2, amountZat: 100000, label: null, memo: null, message: null),
          CheckedPayment(
              address: p2pkh, amountZat: 200000, label: 'Shop', memo: null, message: null, transparent: true),
        ],
      );
      final (read, why) = reviewPayments(testL10n, request.payments, [
        for (final p in request.payments)
          rust_sync.PaymentUriOutput(address: p.address, zatoshi: BigInt.from(p.amountZat), label: p.label),
      ]);
      expect(why, isNull);
      await t.pumpWidget(host(
        c,
        ZeconnectReviewScreen(request: request, deps: seam(Calls(), prepare: (r) => prepared(r, payments: read))),
      ));
      void marked() {
        expect(find.byKey(const Key('zeconnect_payee_public_0')), findsNothing);
        expect(find.byKey(const Key('zeconnect_payee_public_1')), findsOneWidget);
        expect(find.textContaining('Public: anyone can see'), findsOneWidget);
      }

      marked();
      await settle(t, find.byKey(const Key('zeconnect_fee')));
      marked();
      expect(find.byKey(const Key('zeconnect_approve')), findsOneWidget);
    });

    testWidgets('a memo of spaces alone says so', (t) async {
      tallView(t);
      final c = container();
      await t.pumpWidget(host(
        c,
        ZeconnectReviewScreen(
          request: fixtureRequest(),
          deps: seam(Calls(), prepare: (r) => prepared(r, payments: const [
                ReviewPayment(address: orchardUa2, amountZat: 300000, memo: '  \n '),
              ])),
        ),
      ));
      await settle(t, find.byKey(const Key('zeconnect_fee')));
      expect(t.widget<SelectableText>(find.byKey(const Key('zeconnect_memo_0'))).data,
          testL10n.sendMemoWhitespaceOnly);
    });

    testWidgets('light and dark draw from AppColors', (t) async {
      tallView(t);
      for (final b in Brightness.values) {
        final c = ProviderContainer(overrides: [rpcEndpointProvider.overrideWith(_Rpc.new)]);
        await t.pumpWidget(host(
            c, ZeconnectReviewScreen(request: fixtureRequest(), deps: seam(Calls(), prepare: prepared)),
            b: b));
        await settle(t, find.byKey(const Key('zeconnect_fee')));
        final want = b == Brightness.dark ? AppThemeData.dark : AppThemeData.light;
        final page = t.element(find.byType(SendReviewContentColumn));
        expect(Theme.of(page).scaffoldBackgroundColor, want.colors.background.window, reason: '$b');
        final fee = t.widget<Text>(find.byKey(const Key('zeconnect_fee')));
        expect(fee.style?.color, want.colors.text.accent, reason: '$b');
        await t.pumpWidget(const SizedBox());
        c.dispose();
      }
    });
  });

  group('reviewPayments (§6.2 rules 6, 9 and 13)', () {
    List<CheckedPayment> asked({String? memo, String? message}) => [
      const CheckedPayment(address: 'a', amountZat: 1000, label: 'Asha', memo: null, message: null),
      CheckedPayment(address: 'b', amountZat: 2000, label: null, memo: memo, message: message),
    ];
    List<rust_sync.PaymentUriOutput> read({String? memo, String? memoHex, String? message}) => [
      rust_sync.PaymentUriOutput(address: 'a', zatoshi: BigInt.from(1000), label: 'Asha'),
      rust_sync.PaymentUriOutput(
          address: 'b', zatoshi: BigInt.from(2000), memo: memo, memoHex: memoHex, message: message),
    ];

    test('what is shown is what was read: memo, message, label and amount', () {
      final (shown, why) = reviewPayments(
          testL10n, asked(memo: 'Row 1\nRow 2', message: 'Lunch'), read(memo: 'Row 1\nRow 2', message: 'Lunch'));
      expect(why, isNull);
      expect(shown!.map((p) => (p.address, p.amountZat, p.label, p.memo, p.message)), [
        ('a', 1000, 'Asha', null, null),
        ('b', 2000, null, 'Row 1\nRow 2', 'Lunch'),
      ]);
      // Empty text is no memo and no message.
      final (none, _) = reviewPayments(testL10n, asked(), read(memo: '', message: ''));
      expect((none!.last.memo, none.last.message), (null, null));
    });

    test('a memo or message that cannot be shown refuses the whole request', () {
      for (final (r, want) in [
        (read(memoHex: 'ff01'), testL10n.zeconnectMemoUnshown),
        (read(memo: 'pay \u202Eeid'), testL10n.zeconnectMemoUnshown),
        (read(memo: 'a\rb'), testL10n.zeconnectMemoUnshown),
        (read(memo: 'fine', message: 'a\nb'), testL10n.zeconnectMessageUnshown),
        (read(message: 'hidden\u200B'), testL10n.zeconnectMessageUnshown),
      ]) {
        expect(reviewPayments(testL10n, asked(memo: r.last.memo, message: r.last.message), r), (null, want));
      }
    });

    test('payments read otherwise than checked are refused', () {
      expect(reviewPayments(testL10n, asked(), read().sublist(0, 1)).$1, isNull);
      // A memo or a message the core did not read, or read otherwise.
      for (final r in [read(memo: 'x'), read(message: 'x')]) {
        final (shown, why) = reviewPayments(testL10n, asked(), r);
        expect(shown, isNull);
        expect(why, isNotNull);
      }
      expect(reviewPayments(testL10n, asked(memo: 'x'), read(memo: 'y')).$1, isNull);
      expect(reviewPayments(testL10n, asked(memo: 'x'), read()).$1, isNull);
    });

    test('the reasons sent to the app fit a result in every language', () {
      for (final tag in ['en', 'ko', 'zh']) {
        final l = lookupAppLocalizations(Locale(tag));
        for (final s in [l.zeconnectMemoUnshown, l.zeconnectMessageUnshown]) {
          expect(utf8.encode(s).length, lessThanOrEqualTo(200), reason: tag);
          expect(isShownText(s), isTrue, reason: '$tag: $s');
        }
      }
    });
  });

  // PNGs of the review and its status, for a person to look at. Not goldens:
  //   fvm flutter test test/features/zeconnect/zeconnect_review_screen_test.dart \
  //     --update-goldens --dart-define=ZECONNECT_CAPTURE_DIR=<absolute dir>
  group('capture', () {
    setUpAll(() async {
      if (captureDir.isNotEmpty) await loadFigmaCompareFonts();
    });
    for (final b in Brightness.values) {
      for (final stage in ['review', 'sent', 'cannot']) {
        testWidgets('$stage ${b.name}', (t) async {
          t.view.physicalSize = const Size(393 * 2, 1250 * 2);
          t.view.devicePixelRatio = 2;
          addTearDown(t.view.reset);
          final c = container();
          final txid = Uint8List.fromList(List.generate(32, (i) => i * 7 + 1));
          await t.pumpWidget(RepaintBoundary(
            key: const Key('capture'),
            child: host(
              c,
              ZeconnectReviewScreen(
                request: fixtureRequest(),
                deps: stage == 'cannot'
                    ? seam(Calls(),
                        cannot: 'Insufficient balance (have 0.001 ZEC, need 0.00315 ZEC including fee).')
                    : seam(Calls(), prepare: prepared, pays: Broadcast(txid)),
              ),
              b: b,
            ),
          ));
          await settle(t, find.byKey(Key(stage == 'cannot' ? 'zeconnect_cannot' : 'zeconnect_fee')));
          if (stage == 'sent') {
            await tapConsent(t, 'zeconnect_approve');
            await settle(t, find.byKey(const Key('zeconnect_answer')));
            await t.pump(const Duration(seconds: 2));
          }
          await t.runAsync(() async {
            for (final e in find.byType(Image).evaluate()) {
              await precacheImage((e.widget as Image).image, e);
            }
          });
          await t.pump();
          await expectLater(
            find.byKey(const Key('capture')),
            matchesGoldenFile(Uri.file('$captureDir/zeconnect_${stage}_${b.name}.png')),
          );
        }, skip: captureDir.isEmpty);
      }
    }
  });

  group('over the core and a mailbox', () {
    TestMailbox? server;
    setUpAll(() async {
      if (zc.isEmpty) return;
      loadZeconnectLibrary(hostLibraryPath: '$zc/ffi/target/debug/libzeconnect_ffi.dylib');
      markZeconnectLoadedForTest();
      HttpOverrides.global = null;
      server = await startTestMailbox('$zc/mailbox/target/debug/zeconnect-mailbox', port);
    });
    tearDownAll(() => server?.kill());

    /// A paired hub holding one request from the app, whose side is played
    /// through the binding over the offer's route (CONNECT §3.1).
    Future<(ProviderContainer, ffi.Session, Mailbox, IncomingRequest)> paired(WidgetTester t) async {
      HttpOverrides.global = null; // testWidgets answers every request 400
      final c = ProviderContainer(overrides: [
        rpcEndpointProvider.overrideWith(_Rpc.new),
        zeconnectHubProvider.overrideWith((ref) {
          final hub = ZeconnectHub(ref, secrets: _Secrets(), httpClient: directMailboxClient);
          ref.onDispose(hub.dispose);
          return hub;
        }),
      ]);
      final hub = c.read(zeconnectHubProvider);
      final route = server!.route;
      final mailbox = Mailbox(route);
      ffi.Session? session;
      await t.runAsync(() async {
        final pairing = ffi.AppPairing.create(
            route, const ffi.AppHello(appName: 'Splitz', maxZat: 2100000000000000, returnLink: null), now(), 300);
        final m0 = pairing.msg0();
        await mailbox.put(m0.id, m0.frame);
        expect(await hub.pair(pairing.offer().text), isA<Done<String>>());
        final id = pairing.offer().msg1Id;
        for (var i = 0; i < 100 && session == null; i++) {
          final f = await mailbox.get(id);
          if (f != null) {
            final p = pairing.onMsg1(ffi.Fetched(id: id, frame: f), now());
            session = pairing.session();
            await mailbox.put(p.msg2.id, p.msg2.frame);
          } else {
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
        }
        for (var i = 0; i < 100 && hub.connector!.phase != WalletPhase.confirming; i++) {
          await hub.connector!.poll();
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(await hub.confirm('acct-1'), isA<Done<void>>());
        final sent = session!.requestPayment(const [
          ffi.PaymentSpec(address: orchardUa2, amountZat: 100000, label: 'Asha'),
          ffi.PaymentSpec(address: orchardSaplingUa4, amountZat: 200000, label: null),
        ], now() + 3600);
        await mailbox.put(sent.outgoing.id, sent.outgoing.frame);
        for (var i = 0; i < 100 && hub.connector!.requests.isEmpty; i++) {
          await hub.connector!.poll();
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      });
      expect(hub.connector!.requests, hasLength(1));
      return (c, session!, mailbox, hub.connector!.requests.single);
    }

    Future<ffi.PaymentResult> nextResult(WidgetTester t, ffi.Session session, Mailbox mailbox) async {
      ffi.Event? ev;
      for (var i = 0; i < 100 && ev == null; i++) {
        await t.pump(const Duration(milliseconds: 50));
        ev = await t.runAsync<ffi.Event?>(() async {
          for (final id in session.pollIds(4).ids) {
            final f = await mailbox.get(id);
            if (f == null) continue;
            final e = session.receive(ffi.Fetched(id: id, frame: f));
            await mailbox.delete(id);
            if (e is ffi.EventPairingConfirmed) continue;
            return e;
          }
          await Future<void>.delayed(const Duration(milliseconds: 20));
          return null;
        });
      }
      return (ev! as ffi.EventPaymentResult).result;
    }

    Future<void> close(WidgetTester t, ProviderContainer c, Mailbox mailbox) async {
      mailbox.close();
      await t.pumpWidget(const SizedBox());
      c.dispose();
      await t.pump(const Duration(seconds: 16)); // an in-flight GET's timeout
    }

    testWidgets('decline releases the proposal and the app is told declined', (t) async {
      tallView(t);
      final (c, session, mailbox, r) = await paired(t);
      final calls = Calls();
      PreparedPayment? made;
      await t.pumpWidget(host(
          c,
          ZeconnectReviewScreen(
            request: r,
            deps: seam(calls, prepare: (r) => made = prepared(r)),
          )));
      await settle(t, find.byKey(const Key('zeconnect_fee')));
      expect(find.byType(SendReviewInfoSection), findsNWidgets(2));
      expect(find.text('Splitz asks you to pay, in one transaction:'), findsOneWidget);
      expect(textOf(t, 'zeconnect_app_name_claim'), testL10n.zeconnectAppNameClaim('Splitz'));
      await t.tap(find.byKey(const Key('zeconnect_decline')));
      await t.pump();
      // Approve is held while the decline is sent.
      final approve = find.byKey(const Key('zeconnect_approve'));
      if (approve.evaluate().isNotEmpty) {
        expect(t.widget<AppButton>(approve).onPressed, isNull);
        await t.tap(approve, warnIfMissed: false);
      }
      final res = await nextResult(t, session, mailbox);
      expect(res.status, ffi.ResultStatus.declined);
      expect(hexOf(res.requestId), r.requestIdHex);
      expect(calls.released, [same(made)]);
      expect(calls.paid, isEmpty);
      await settle(t, find.byKey(const Key('zeconnect_answer')));
      expect(
        t.widget<MobileTransactionProgressScreen>(find.byType(MobileTransactionProgressScreen)).title,
        'Declined',
      );
      await close(t, c, mailbox);
    }, skip: zc.isEmpty, timeout: const Timeout(Duration(minutes: 2)));

    for (final b in Brightness.values) {
      testWidgets('capture connect screen, paired, ${b.name}', (t) async {
        await t.runAsync(loadFigmaCompareFonts);
        t.view.physicalSize = const Size(393 * 2, 852 * 2);
        t.view.devicePixelRatio = 2;
        addTearDown(t.view.reset);
        final (c, _, mailbox, _) = await paired(t);
        await t.pumpWidget(RepaintBoundary(
          key: const Key('capture'),
          child: host(c, const ZeconnectScreen(), b: b),
        ));
        await settle(t, find.byKey(const Key('zeconnect_paired')));
        await t.pump();
        await expectLater(
          find.byKey(const Key('capture')),
          matchesGoldenFile(Uri.file('$captureDir/zeconnect_connect_paired_${b.name}.png')),
        );
        await close(t, c, mailbox);
      }, skip: zc.isEmpty || captureDir.isEmpty, timeout: const Timeout(Duration(minutes: 2)));
    }

    testWidgets('a request it cannot pay is answered not built with the reason', (t) async {
      tallView(t);
      final (c, session, mailbox, r) = await paired(t);
      await t.pumpWidget(host(
          c,
          ZeconnectReviewScreen(
            request: r,
            deps: seam(Calls(), cannot: 'Insufficient balance.'),
          )));
      await settle(t, find.byKey(const Key('zeconnect_not_built')));
      await tapConsent(t, 'zeconnect_not_built');
      final res = await nextResult(t, session, mailbox);
      expect(res.status, ffi.ResultStatus.notBuilt);
      expect(res.reason, 'Insufficient balance.');
      await close(t, c, mailbox);
    }, skip: zc.isEmpty, timeout: const Timeout(Duration(minutes: 2)));
  });
}
