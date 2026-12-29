// What stands between a stray tap and a payment or a pairing: no button on a
// review until its fee or quote is known, then Decline and Approve together,
// side by side, and the wait of ConsentWait.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart' show debugSemanticsDisableAnimations;
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_consent.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_handoff.dart' show kZeconnectHandoffChannelName;
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_hub.dart' show zeconnectHubProvider;
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_logic.dart' show PayEnd;
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_screen.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_swap.dart' show SwapPayDeps;
import 'package:zeconnect_wallet/zeconnect_wallet.dart' show BuiltUnsent;

import 'support/consent.dart';
import 'support/swap_fakes.dart' as swaps;
import 'zeconnect_review_screen_test.dart' as review;

void main() {
  for (final phone in [const Size(390, 844), const Size(412, 915), const Size(360, 640)]) {
    for (final swap in [false, true]) {
      final k = swap ? 'zeconnect_swap_' : 'zeconnect_';
      final fee = swap ? 'quote' : 'fee';

      /// The review over a page, its fee or quote held until [gate].
      Future<(Completer<void>, review.Calls, GlobalKey<NavigatorState>)> open(WidgetTester t, {String? cannot}) async {
        t.view.physicalSize = phone;
        t.view.devicePixelRatio = 1;
        addTearDown(t.view.reset);
        final gate = Completer<void>();
        final calls = review.Calls();
        final ProviderContainer c = review.container();
        final nav = GlobalKey<NavigatorState>();
        await t.pumpWidget(review.host(c, const Scaffold(body: Text('under')), navigator: nav));
        final d = swaps.deps(swaps.OneClick(), swaps.Sender());
        final screen = swap
            ? ZeconnectSwapReviewScreen(
                request: swaps.incoming(swaps.usdcBase),
                deps: SwapPayDeps(
                  provider: d.provider,
                  sender: d.sender,
                  reserveRefundAddress: (a) async {
                    await gate.future;
                    if (cannot != null) throw StateError(cannot);
                    return d.reserveRefundAddress(a);
                  },
                  quoteWithRefund: d.quoteWithRefund,
                  isHardwareAccount: d.isHardwareAccount,
                ),
              )
            : ZeconnectReviewScreen(
                request: review.fixtureRequest(),
                deps: ZeconnectPayDeps(
                  prepare: (_, _, r) async {
                    await gate.future;
                    return (cannot == null ? review.prepared(r) : null, cannot);
                  },
                  release: (_, p) async => calls.released.add(p),
                  pay: (_, hub, p) async {
                    calls.paid.add((hub, p));
                    return const PayEnd(BuiltUnsent(reason: 'not modelled.'));
                  },
                ),
              );
        if (swap) c.read(zeconnectHubProvider).accountUuid = 'acct';
        unawaited(nav.currentState!.push(MaterialPageRoute<void>(builder: (_) => screen)));
        await t.pump();
        await t.pump(const Duration(seconds: 1));
        return (gate, calls, nav);
      }

      Finder key(String name) => find.byKey(Key('$k$name'), skipOffstage: false);
      Finder working() => find.text(swap ? 'Getting a quote…' : 'Working out the fee…', skipOffstage: false);
      Future<void> ready(WidgetTester t, Completer<void> gate) async {
        gate.complete();
        for (var i = 0; i < 40 && working().evaluate().isNotEmpty; i++) {
          await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
          await t.pump();
        }
        expect(working(), findsNothing);
      }

      testWidgets('${swap ? 'swap' : 'payment'}: no button until the $fee, then both at once, side by side ($phone)',
          (t) async {
        final (gate, calls, _) = await open(t);
        await t.pump(const Duration(seconds: 2));
        expect(working(), findsOneWidget);
        for (final name in ['decline', 'approve', 'not_built', 'retry']) {
          expect(key(name), findsNothing);
        }
        expect(find.text('Decline', skipOffstage: false), findsNothing);
        await ready(t, gate);
        expect(key('decline'), findsOneWidget);
        expect(key('approve'), findsOneWidget);
        expect(key('not_built'), findsNothing);
        expect(live(t, '${k}decline'), isTrue);
        expect(live(t, '${k}approve'), isFalse, reason: 'the wait starts when it appears');
        await t.ensureVisible(key('approve'));
        await t.pump();
        await t.tap(key('approve'), warnIfMissed: false);
        await t.pump(const Duration(milliseconds: 700));
        expect(live(t, '${k}approve'), isFalse);
        expect(calls.paid, isEmpty);
        final approving = find.bySemanticsLabel('Approve and send');
        expect(t.getSemantics(approving), isSemantics(isButton: true, hasEnabledState: true, isEnabled: false));
        await armed(t, '${k}approve');
        expect(t.getSemantics(approving), isSemantics(isEnabled: true, hasTapAction: true));

        final decline = t.getRect(key('decline'));
        final approve = t.getRect(key('approve'));
        expect(decline.right, lessThan(approve.left));
        expect(approve.right, lessThanOrEqualTo(phone.width));
        if (swap) {
          // What opens above them moves both down, never across.
          await t.ensureVisible(key('token_id'));
          await t.pump();
          await t.tap(key('token_id'));
          await t.pump();
          expect(key('asset'), findsOneWidget);
          expect(t.getRect(key('decline')).left, decline.left);
          expect(t.getRect(key('decline')).right, lessThan(t.getRect(key('approve')).left));
        }
        expect(t.takeException(), isNull);
      });

      testWidgets('${swap ? 'swap' : 'payment'}: cannot be paid, both answers at once ($phone)', (t) async {
        final (gate, calls, _) = await open(t, cannot: 'Insufficient balance.');
        await ready(t, gate);
        expect(key('not_built'), findsOneWidget);
        expect(key('retry'), findsOneWidget);
        expect(key('decline'), findsNothing);
        expect(key('approve'), findsNothing);
        expect(find.descendant(of: key('not_built'), matching: find.text('Cancel payment')), findsOneWidget);
        expect(find.descendant(of: key('retry'), matching: find.text('Try again')), findsOneWidget);
        expect(t.getRect(key('not_built')).right, lessThan(t.getRect(key('retry')).left));
        await armed(t, '${k}retry');
        expect(live(t, '${k}not_built'), isTrue);
        expect(calls.paid, isEmpty);
        expect(t.takeException(), isNull);
      });

      testWidgets('${swap ? 'swap' : 'payment'}: Back leaves while the $fee is worked out ($phone)', (t) async {
        final (gate, calls, nav) = await open(t);
        expect(await nav.currentState!.maybePop(), isTrue);
        await t.pump();
        await t.pump(const Duration(seconds: 1));
        expect(find.text('under'), findsOneWidget);
        expect(key('decline'), findsNothing);
        gate.complete();
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await t.pump();
        expect(calls.paid, isEmpty);
        if (!swap) expect(calls.released, hasLength(1), reason: 'the proposal that came late');
        expect(t.takeException(), isNull);
      });
    }
  }

  group('ConsentWait', () {
    late int taps;
    late ValueNotifier<(String, bool)> shown;
    setUp(() {
      taps = 0;
      shown = ValueNotifier(('a', true));
    });
    Widget button() => Scaffold(
          body: ValueListenableBuilder(
            valueListenable: shown,
            builder: (_, v, _) => ConsentWait(
              action: v.$1,
              onPressed: v.$2 ? () => taps++ : null,
              builder: (_, onPressed) => TextButton(onPressed: onPressed, child: const Text('Approve')),
            ),
          ),
        );
    bool takes(WidgetTester t) => t.widget<TextButton>(find.byType(TextButton)).onPressed != null;

    testWidgets('takes a tap after the wait, and waits again once live again', (t) async {
      await t.pumpWidget(MaterialApp(home: button()));
      await t.pump(const Duration(milliseconds: 780));
      await t.tap(find.byType(TextButton), warnIfMissed: false);
      expect(taps, 0);
      await t.pump(const Duration(milliseconds: 40));
      await t.tap(find.byType(TextButton));
      expect(taps, 1);
      shown.value = ('a', false);
      await t.pump();
      shown.value = ('a', true);
      await t.pump();
      expect(takes(t), isFalse);
      await t.pumpAndSettle();
      expect(takes(t), isTrue);
    });

    testWidgets('another action in its place waits again', (t) async {
      await t.pumpWidget(MaterialApp(home: button()));
      await t.pumpAndSettle();
      expect(takes(t), isTrue);
      shown.value = ('b', true);
      await t.pump();
      expect(takes(t), isFalse);
      await t.pumpAndSettle();
      expect(takes(t), isTrue);
    });

    testWidgets('waits from the end of the opening transition, and again once uncovered', (t) async {
      final nav = GlobalKey<NavigatorState>();
      await t.pumpWidget(MaterialApp(navigatorKey: nav, home: const Text('home')));
      nav.currentState!.push(PageRouteBuilder<void>(
          transitionDuration: const Duration(seconds: 1), pageBuilder: (_, _, _) => button()));
      await t.pump();
      await t.pump(const Duration(milliseconds: 990));
      await t.pump(const Duration(milliseconds: 20));
      await t.pump(const Duration(milliseconds: 700));
      expect(takes(t), isFalse);
      await t.pumpAndSettle();
      expect(takes(t), isTrue);
      nav.currentState!.push(DialogRoute<void>(context: nav.currentContext!, builder: (_) => const AlertDialog()));
      await t.pumpAndSettle();
      nav.currentState!.pop();
      await t.pump();
      expect(takes(t), isFalse);
      await t.pumpAndSettle();
      expect(takes(t), isTrue);
    });

    testWidgets('waits again when the app comes back to the front', (t) async {
      await t.pumpWidget(MaterialApp(home: button()));
      await t.pumpAndSettle();
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pump();
      expect(takes(t), isFalse);
      await t.pumpAndSettle();
      expect(takes(t), isTrue);
    });

    for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
      testWidgets('${platform.name}: other windows are kept off while a button that pays or pairs is shown', (t) async {
        debugDefaultTargetPlatformOverride = platform;
        const channel = MethodChannel(kZeconnectHandoffChannelName);
        final told = <Object?>[];
        t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
          told.add((call.method, (call.arguments as Map)['shown']));
          return null;
        });
        addTearDown(() => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
        List<Object?> want(List<bool> shown) =>
            [if (platform == TargetPlatform.android) for (final s in shown) ('approvalShown', s)];
        final nav = GlobalKey<NavigatorState>();
        await t.pumpWidget(MaterialApp(navigatorKey: nav, home: const Text('home')));
        expect(told, isEmpty);
        nav.currentState!.push(MaterialPageRoute<void>(builder: (_) => button()));
        await t.pump();
        expect(told, want([true]));
        // A second approval over the first: still kept off until both go.
        nav.currentState!.push(MaterialPageRoute<void>(builder: (_) => button()));
        await t.pumpAndSettle();
        nav.currentState!.pop();
        await t.pumpAndSettle();
        expect(told, want([true]));
        nav.currentState!.pop();
        await t.pumpAndSettle();
        expect(told, want([true, false]));
        debugDefaultTargetPlatformOverride = null;
      });
    }

    testWidgets('reduced motion does not shorten the wait', (t) async {
      debugSemanticsDisableAnimations = true;
      addTearDown(() => debugSemanticsDisableAnimations = null);
      await t.pumpWidget(MaterialApp(home: button()));
      await t.pump(const Duration(milliseconds: 700));
      expect(takes(t), isFalse);
      await t.pump(const Duration(milliseconds: 200));
      expect(takes(t), isTrue);
    });
  });
}
