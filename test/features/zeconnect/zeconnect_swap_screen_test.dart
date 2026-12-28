// The swap review screen (zeconnect CONNECT §6.6 rule 6) over the real
// NEAR Intents adapter and the fakes in support/swap_fakes.dart.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zcash_wallet/src/core/layout/mobile/mobile_top_nav.dart';
import 'package:zcash_wallet/src/core/l10n/app_language.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_hub.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_screen.dart';
import 'package:zcash_wallet/src/providers/rpc_endpoint_provider.dart';
import 'package:zeconnect_wallet/testing.dart';

import '../../support/test_l10n.dart';
import 'support/swap_fakes.dart';

void main() {
  group('review screen', () {
    testWidgets('shows every field of §6.6 rule 6 before approval', (tester) async {
      tester.view.physicalSize = const Size(1200, 4000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final container = ProviderContainer(overrides: [rpcEndpointProvider.overrideWith(TestRpc.new)]);
      addTearDown(container.dispose);
      container.read(zeconnectHubProvider).accountUuid = 'acct';
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          home: ZeconnectSwapReviewScreen(request: incoming(usdcBase), deps: deps(OneClick(), Sender())),
        ),
      ));
      for (var i = 0; i < 20 && find.byKey(const Key('zeconnect_swap_deposit')).evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
      }
      expect(find.descendant(of: find.byType(MobileTopNav), matching: find.text('Review Send')), findsOneWidget);
      String text(String key) {
        final tile = tester.widget<ListTile>(find.byKey(Key(key)));
        return (tile.subtitle! as SelectableText).data!;
      }
      expect(text('zeconnect_swap_recipient'), recipient);
      // Vizor's name for what the identifier resolved to; the identifier
      // itself only on request (SWAP §2 rule 6).
      expect(text('zeconnect_swap_asset_name'), 'USDC on Base');
      expect(find.byKey(const Key('zeconnect_swap_asset')), findsNothing);
      expect(find.textContaining('eip155:'), findsNothing);
      await tester.tap(find.byKey(const Key('zeconnect_swap_token_id')));
      await tester.pump();
      expect(text('zeconnect_swap_asset'), baseUsdc);
      expect(text('zeconnect_swap_label'), 'Ana');
      expect(text('zeconnect_swap_zat'), contains('1.5'));
      expect(text('zeconnect_swap_provider'), 'NEAR Intents');
      expect(text('zeconnect_swap_quoted'), contains('60 USDC'));
      expect(find.byKey(const Key('zeconnect_swap_owed')), findsNothing, reason: 'the app gave none');
      expect(text('zeconnect_swap_deposit'), depositAddress);
      expect(find.byKey(const Key('zeconnect_swap_public')), findsOneWidget);
      expect(find.byKey(const Key('zeconnect_swap_approve')), findsOneWidget);
      expect(find.byKey(const Key('zeconnect_swap_not_built')), findsNothing);
    });

    testWidgets('what the app says is owed is beside what the quote delivers', (tester) async {
      tester.view.physicalSize = const Size(1200, 4000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final container = ProviderContainer(overrides: [rpcEndpointProvider.overrideWith(TestRpc.new)]);
      addTearDown(container.dispose);
      container.read(zeconnectHubProvider).accountUuid = 'acct';
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          home: ZeconnectSwapReviewScreen(
            request: incoming(usdcBase.copyWith(owed: '61.25')),
            deps: deps(OneClick(), Sender()),
          ),
        ),
      ));
      final owed = find.byKey(const Key('zeconnect_swap_owed'));
      for (var i = 0; i < 20 && owed.evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
      }
      final tile = tester.widget<ListTile>(owed);
      expect((tile.subtitle! as SelectableText).data, '61.25 USDC');
      // The app's figure, said to be the app's.
      expect((tile.title! as Text).data, testL10n.zeconnectSwapOwed('The app'));
      final quoted = tester.getRect(find.byKey(const Key('zeconnect_swap_quoted')));
      // The next row, with nothing between them but the rows' spacing.
      expect(tester.getRect(owed).top - quoted.bottom, inInclusiveRange(0, 24));
    });

    testWidgets('a request it cannot pay offers cancel and try again, never approve', (tester) async {
      tester.view.physicalSize = const Size(1200, 4000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final container = ProviderContainer(overrides: [rpcEndpointProvider.overrideWith(TestRpc.new)]);
      addTearDown(container.dispose);
      container.read(zeconnectHubProvider).accountUuid = 'acct';
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          home: ZeconnectSwapReviewScreen(
            request: incoming(const SwapPaymentSpec(zat: 5, asset: arbUsdc, recipient: recipient, label: '', expires: 0)),
            deps: deps(OneClick(), Sender()),
          ),
        ),
      ));
      for (var i = 0; i < 20 && find.byKey(const Key('zeconnect_swap_cannot')).evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
      }
      expect(find.byKey(const Key('zeconnect_swap_cannot')), findsOneWidget);
      expect(find.byKey(const Key('zeconnect_swap_not_built')), findsOneWidget);
      expect(find.byKey(const Key('zeconnect_swap_retry')), findsOneWidget);
      expect(find.byKey(const Key('zeconnect_swap_decline')), findsNothing);
      expect(find.byKey(const Key('zeconnect_swap_approve')), findsNothing);
      expect(find.byKey(const Key('zeconnect_swap_label')), findsNothing);
    });
  });

}
