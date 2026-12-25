// Swap payment requests (zeconnect CONNECT §6.6) answered through Vizor's
// NEAR Intents adapter: the real adapter over the 1Click fake in
// support/swap_fakes.dart, a fake deposit sender, and (hub tests) the real
// zeconnect core and a real mailbox with the package's TestApp as the app:
//
//   fvm flutter test test/features/zeconnect/zeconnect_swap_test.dart \
//     --dart-define=VIZOR_ZECONNECT=true --dart-define=ZC=<zeconnect checkout>
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zcash_wallet/src/features/swap/domain/swap_contract.dart';
import 'package:zcash_wallet/src/features/swap/integrations/near_intents/near_intents_one_click_swap_adapter.dart';
import 'package:zcash_wallet/src/features/swap/models/swap_deposit_broadcast_result.dart';
import 'package:zcash_wallet/src/features/swap/providers/swap_zec_staging_address_service.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_hub.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_native.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_store.dart' show kZeconnectConnectorKey;
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_swap.dart';
import 'package:zcash_wallet/src/providers/rpc_endpoint_provider.dart';
import 'package:zeconnect_wallet/testing.dart';
import 'package:zeconnect_wallet/zeconnect_wallet.dart';

import 'support/swap_fakes.dart';

import '../../support/direct_mailbox_client.dart';
import 'support/signing.dart';

const zc = String.fromEnvironment('ZC');
// The directory listens on port, its Oblivious HTTP relay on port + 1.
const port = 18767;
const skipNoZc = zc == '' ? 'needs --dart-define=ZC=<zeconnect checkout>' : null;

int now() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

void main() {
  group('pure', () {
    test('a CAIP-19 id resolves by chain id, asset namespace and address', () {
      final assets = [
        SwapAsset.live(assetId: ethUsdcId, symbol: 'USDC', blockchain: 'eth', decimals: 6,
            contractAddress: '0xa0b86991c6218b36c1d19d4a2e9eb0ce3606eb48'),
        SwapAsset.live(assetId: baseUsdcId, symbol: 'USDC', blockchain: 'base', decimals: 6,
            contractAddress: '0x833589fcd6edb6e08f4c7c32d4f71b54bda02913'),
      ];
      expect(matchSwapAsset(assets, baseUsdc).$1?.assetId, baseUsdcId);
      expect(matchSwapAsset(assets, ethUsdc).$1?.assetId, ethUsdcId);
      // An eip155 address is compared without ASCII case: EIP-55 case is a
      // checksum.
      expect(matchSwapAsset(assets, 'eip155:8453/erc20:0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913').$1?.assetId,
          baseUsdcId);
      // The address on another chain, or under another asset namespace,
      // names another token.
      expect(matchSwapAsset(assets, 'eip155:1/erc20:0x833589fcd6edb6e08f4c7c32d4f71b54bda02913').$1, isNull);
      expect(matchSwapAsset(assets, 'eip155:8453/erc721:0x833589fcd6edb6e08f4c7c32d4f71b54bda02913').$1, isNull);
      final (none, why) = matchSwapAsset(assets, arbUsdc);
      expect(none, isNull);
      expect(why, contains(arbUsdc));
      // A symbol is not an identifier.
      final (sym, symWhy) = matchSwapAsset(assets, 'USDC');
      expect(sym, isNull);
      expect(symWhy, contains('cannot read'));
      // An asset without an address is never matched.
      expect(matchSwapAsset([SwapAsset.live(assetId: baseUsdcId, symbol: 'USDC', blockchain: 'base', decimals: 6)], baseUsdc).$1,
          isNull);
      // Two distinct assets for one id: refused.
      final dup = [...assets, SwapAsset.live(assetId: 'nep141:other', symbol: 'usdc', blockchain: 'base', decimals: 6,
          contractAddress: '0x833589FCD6EDB6E08F4C7C32D4F71B54BDA02913')];
      final (d, dwhy) = matchSwapAsset(dup, baseUsdc);
      expect(d, isNull);
      expect(dwhy, contains('more than once'));
      // Only ASCII letters fold.
      expect(asciiFold('BASEİ'), 'baseİ');
    });

    test('other namespaces compare exactly, escapes decoded', () {
      final assets = [
        SwapAsset.live(assetId: 'nep141:sol', symbol: 'USDC', blockchain: 'sol', decimals: 6,
            contractAddress: 'EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v'),
        SwapAsset.live(assetId: 'nep141:sui', symbol: 'USDC', blockchain: 'sui', decimals: 6,
            contractAddress: '0xdba34672e30cb065b1f93e3ab55318768fd6fef66c15942c9f7cb846e2f900e7::usdc::USDC'),
        SwapAsset.live(assetId: 'nep245:stellar', symbol: 'USDC', blockchain: 'stellar', decimals: 7,
            contractAddress: 'GA5ZSEJYB37JRC5AVCIA5MOP4RHTM335X2KGX3IHOJAPP5RE34K4KZVN'),
      ];
      expect(matchSwapAsset(assets, 'solana:5eykt4UsFv8P8NJdTREpY1vzqKqZKvdp/token:EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v').$1?.assetId,
          'nep141:sol');
      // A base58 mint is case-sensitive.
      expect(matchSwapAsset(assets, 'solana:5eykt4UsFv8P8NJdTREpY1vzqKqZKvdp/token:epjfwdd5aufqssqem2qn1xzybapc8g4weggkzwytdt1v').$1,
          isNull);
      expect(matchSwapAsset(assets,
              'sui:mainnet/coin:0xdba34672e30cb065b1f93e3ab55318768fd6fef66c15942c9f7cb846e2f900e7%3A%3Ausdc%3A%3AUSDC').$1?.assetId,
          'nep141:sui');
      expect(matchSwapAsset(assets, 'stellar:pubnet/asset:USDC-GA5ZSEJYB37JRC5AVCIA5MOP4RHTM335X2KGX3IHOJAPP5RE34K4KZVN').$1?.assetId,
          'nep245:stellar');
      // ZEC is never a swap's payout.
      expect(matchSwapAsset([SwapAsset.zec, ...assets], 'bip122:00040fe8ec8471911baa1db1266ea15d/slip44:133').$1, isNull);
      expect(caipDecoded('alice%5F1.near'), 'alice_1.near');
      expect(caipDecoded('bad%ZZ'), isNull);
    });

    test("every USDC id Splitz sends resolves against 1Click's listing, to that chain", () {
      // (blockchain, decimals, contractAddress) of each USDC row of a
      // captured GET /v0/tokens answer (SplitzApp
      // protocol/tools/contracts/fixtures/tokens.json), and the id Splitz
      // sends for that chain (SplitzApp app/lib/src/bills/usdc_assets.dart).
      const rows = [
        ('aptos', 6, '0xbae207659db88bea0cbead6da0ed00aac12edcdda169e591cd41c94180b46f3b',
            'aptos:1/aip21:0xbae207659db88bea0cbead6da0ed00aac12edcdda169e591cd41c94180b46f3b'),
        ('arb', 6, '0xaf88d065e77c8cc2239327c5edb3a432268e5831', arbUsdc),
        ('avax', 6, '0xb97ef9ef8734c71904d8002f8b6bc66dd9c48a6e',
            'eip155:43114/erc20:0xb97ef9ef8734c71904d8002f8b6bc66dd9c48a6e'),
        ('base', 6, '0x833589fcd6edb6e08f4c7c32d4f71b54bda02913', baseUsdc),
        ('bsc', 18, '0x8ac76a51cc950d9822d68b83fe1ad97b32cd580d',
            'eip155:56/erc20:0x8ac76a51cc950d9822d68b83fe1ad97b32cd580d'),
        ('eth', 6, '0xa0b86991c6218b36c1d19d4a2e9eb0ce3606eb48', ethUsdc),
        ('gnosis', 6, '0x2a22f9c3b484c3629090feed35f17ff8f88f76f0',
            'eip155:100/erc20:0x2a22f9c3b484c3629090feed35f17ff8f88f76f0'),
        ('monad', 6, '0x754704bc059f8c67012fed69bc8a327a5aafb603',
            'eip155:143/erc20:0x754704bc059f8c67012fed69bc8a327a5aafb603'),
        ('near', 6, '17208628f84f5d6ad33f0da3bbbeb27ffcb398eac501a31bd6ad2011e36133a1', nearUsdc),
        ('op', 6, '0x0b2c639c533813f4aa9d7837caf62653d097ff85',
            'eip155:10/erc20:0x0b2c639c533813f4aa9d7837caf62653d097ff85'),
        ('pol', 6, '0x3c499c542cef5e3811e1192ce70d8cc03d5c3359',
            'eip155:137/erc20:0x3c499c542cef5e3811e1192ce70d8cc03d5c3359'),
        ('sol', 6, 'EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v',
            'solana:5eykt4UsFv8P8NJdTREpY1vzqKqZKvdp/token:EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v'),
        ('stellar', 7, 'GA5ZSEJYB37JRC5AVCIA5MOP4RHTM335X2KGX3IHOJAPP5RE34K4KZVN',
            'stellar:pubnet/asset:USDC-GA5ZSEJYB37JRC5AVCIA5MOP4RHTM335X2KGX3IHOJAPP5RE34K4KZVN'),
        ('sui', 6, '0xdba34672e30cb065b1f93e3ab55318768fd6fef66c15942c9f7cb846e2f900e7::usdc::USDC',
            'sui:mainnet/coin:0xdba34672e30cb065b1f93e3ab55318768fd6fef66c15942c9f7cb846e2f900e7%3A%3Ausdc%3A%3AUSDC'),
        ('xlayer', 6, '0x74b7f16337b8972027f6196a17a631ac6de26d22',
            'eip155:196/erc20:0x74b7f16337b8972027f6196a17a631ac6de26d22'),
      ];
      final assets = [
        for (final (chain, decimals, address, _) in rows)
          SwapAsset.live(assetId: 'id:$chain', symbol: 'USDC', blockchain: chain, decimals: decimals,
              contractAddress: address),
      ];
      for (final (chain, _, _, id) in rows) {
        final (a, why) = matchSwapAsset(assets, id);
        expect(a?.assetId, 'id:$chain', reason: '$id: $why');
      }
      expect(rows.length, swapCaipChains.length);
    });

    test('zat as an exact decimal text', () {
      expect(zatDecimalText(150000000), '1.5');
      expect(zatDecimalText(1), '0.00000001');
      expect(zatDecimalText(2100000000000000), '21000000');
      expect(zatDecimalText(718453), '0.00718453');
    });

    test('provider name is printable ASCII', () {
      expect(swapProviderName('NEAR Intents'), 'near-intents');
      expect(isPrintableAscii('near-intents', 64), isTrue);
      expect(isPrintableAscii('NEAR Intents', 64), isFalse);
      expect(isPrintableAscii('', 64), isFalse);
      expect(isPrintableAscii('a' * 64, 64), isTrue);
      expect(isPrintableAscii('a' * 65, 64), isFalse);
    });

    test('a record keeps its swap deposit across encode and decode', () {
      const d = SwapDeposit(provider: 'near-intents', depositAddress: depositAddress, depositMemo: '42', reference: 'corr-1');
      final recs = RequestRecords({
        'a': const RequestRecord(RecordState.signing, deposit: d),
        'b': recordFor(Broadcast(txidBytes(explorer)!), deposit: d),
        'c': recordFor(const Declined()),
      });
      final back = RequestRecords.decode(recs.encode());
      for (final k in ['a', 'b']) {
        final got = back.byId[k]!.deposit!;
        expect((got.provider, got.depositAddress, got.depositMemo, got.reference),
            ('near-intents', depositAddress, '42', 'corr-1'));
      }
      expect(back.byId['c']!.deposit, isNull);
      expect(back.byId['b']!.txid, explorer);
      // A record written before deposits existed still reads.
      expect(RequestRecords.decode('{"v":1,"r":{"x":{"s":"declined"}}}').byId['x']!.deposit, isNull);
      expect(() => RequestRecords.decode('{"v":1,"r":{"x":{"s":"signing","d":"t1"}}}'), throwsFormatException);
    });
  });

  group('prepareSwap', () {
    test('quotes exactly zat, exact input, to the matched asset, refund to the wallet', () async {
      final t = OneClick();
      final (p, why) = await prepareSwap(deps: deps(t, Sender()), accountUuid: 'acct', request: incoming(usdcBase));
      expect(why, isNull);
      final (path, body) = t.posts.single;
      expect(path, '/v0/quote');
      expect(body['swapType'], 'EXACT_INPUT');
      expect(body['amount'], '150000000');
      expect(body['originAsset'], 'nep141:zec.omft.near');
      expect(body['destinationAsset'], baseUsdcId);
      expect(body['recipient'], recipient);
      expect(body['refundTo'], refund);
      expect(p!.feeZat, 15000);
      expect(p.totalWithFeeZat, 150015000);
      expect((p.deposit.provider, p.deposit.depositAddress, p.deposit.depositMemo, p.deposit.reference),
          ('near-intents', depositAddress, '', 'corr-1'));
    });

    test('one zatoshi is quoted as one zatoshi', () async {
      final t = OneClick();
      final (p, _) = await prepareSwap(
          deps: deps(t, Sender()),
          accountUuid: 'acct',
          request: incoming(const SwapPaymentSpec(zat: 1, asset: ethUsdc, recipient: recipient, label: '', expires: 0)));
      expect(t.posts.single.$2['amount'], '1');
      expect(t.posts.single.$2['destinationAsset'], ethUsdcId);
      expect(p!.quote.sellAmountBaseUnits, BigInt.one);
    });

    test('the recipient is quoted with its escapes decoded', () async {
      final t = OneClick();
      final (p, why) = await prepareSwap(
          deps: deps(t, Sender()),
          accountUuid: 'acct',
          request: incoming(const SwapPaymentSpec(zat: 1000, asset: nearUsdc, recipient: 'alice%5F1.near', label: '', expires: 0)));
      expect(why, isNull);
      expect(t.posts.single.$2['recipient'], 'alice_1.near');
      expect(t.posts.single.$2['destinationAsset'], nearUsdcId);
      expect(p!.asset.assetId, nearUsdcId);
    });

    test('a one-time refund address: the quote is taken on its refund key, which the deposit funds from', () async {
      final t = OneClick();
      final quotedWith = <SwapZecStagingAddress>[];
      final d = deps(t, Sender(), refundIndex: BigInt.from(3), quotedWith: quotedWith);
      final (p, why) = await prepareSwap(deps: d, accountUuid: 'acct', request: incoming(usdcBase));
      expect(why, isNull);
      expect(quotedWith.single.refundIndex, BigInt.from(3));
      expect(t.posts.single.$2['refundTo'], refund);
      expect(p!.refundAddress, refund);
      // paySwapAndAnswer hands p.quote to the deposit sender, which funds
      // from the refund key when the quote carries its index.
      expect(p.quote.swapRefundIndex, BigInt.from(3));
    });

    test('the amount reported as quoted is the one shown, as a number the result can carry', () async {
      final (p, _) = await prepareSwap(deps: deps(OneClick(), Sender()), accountUuid: 'acct', request: incoming(usdcBase));
      expect((p!.quote.receiveEstimateText, p.deposit.quoted), ('60 USDC', '60'));
      SwapQuote shown(String text) => SwapQuote(
        direction: p.quote.direction,
        sellAsset: p.quote.sellAsset,
        receiveAsset: p.quote.receiveAsset,
        externalAsset: p.quote.externalAsset,
        mode: p.quote.mode,
        sellAmount: p.quote.sellAmount,
        receiveAmount: p.quote.receiveAmount,
        minimumReceiveAmount: p.quote.minimumReceiveAmount,
        providerLabel: p.quote.providerLabel,
        feeLabel: p.quote.feeLabel,
        quoteExpiresAt: p.quote.quoteExpiresAt,
        depositInstruction: p.quote.depositInstruction,
        receiveEstimateTextOverride: text,
      );
      for (final (text, want) in [
        ('0.987858 USDC', '0.987858'),
        ('0 USDC', ''), ('0.00 USDC', ''), ('1,000 USDC', ''), ('1e3 USDC', ''), ('.5 USDC', ''), //
        ('60 USDT', ''), ('60', ''), ('${'9' * 40} USDC', '9' * 40), ('${'9' * 41} USDC', ''),
      ]) {
        expect(quotedAmountText(shown(text)), want, reason: text);
      }
    });

    test('an ordinary refund address: the quote carries no refund key', () async {
      final quotedWith = <SwapZecStagingAddress>[];
      final (p, _) = await prepareSwap(deps: deps(OneClick(), Sender(), quotedWith: quotedWith), accountUuid: 'acct', request: incoming(usdcBase));
      expect(quotedWith.single.isPrivate, isFalse);
      expect(p!.quote.swapRefundIndex, isNull);
    });

    test('a refund address that cannot be prepared: not built, nothing quoted', () async {
      final t = OneClick();
      final base = deps(t, Sender());
      final d = SwapPayDeps(
        provider: base.provider,
        sender: base.sender,
        reserveRefundAddress: (_) async => throw const NearSwapPrivacyUnknownException(),
        quoteWithRefund: base.quoteWithRefund,
        isHardwareAccount: base.isHardwareAccount,
      );
      final (p, why) = await prepareSwap(deps: d, accountUuid: 'acct', request: incoming(usdcBase));
      expect(p, isNull);
      expect(why, startsWith('The test wallet could not prepare a refund address'));
      expect(t.posts, isEmpty);
    });

    test('an asset the provider lacks: not built, nothing quoted', () async {
      final t = OneClick();
      final s = Sender();
      final (p, why) = await prepareSwap(
        deps: deps(t, s),
        accountUuid: 'acct',
        request: incoming(const SwapPaymentSpec(zat: 150000000, asset: arbUsdc, recipient: recipient, label: '', expires: 0)),
      );
      expect(p, isNull);
      expect(why, contains(arbUsdc));
      expect(t.posts, isEmpty);
      expect(s.sent, isEmpty);
    });

    test('a quote for another amount is refused', () async {
      final (p, why) = await prepareSwap(
          deps: deps(OneClick(amountIn: '149999999'), Sender()), accountUuid: 'acct', request: incoming(usdcBase));
      expect(p, isNull);
      expect(why, isNotNull);
    });

    test('a deposit that needs a memo is refused: the sender cannot carry one', () async {
      final (p, why) = await prepareSwap(
          deps: deps(OneClick(depositMemo: '42'), Sender()), accountUuid: 'acct', request: incoming(usdcBase));
      expect(p, isNull);
      expect(why, contains('memo'));
    });

    test('no account, hardware account, or an unbuildable deposit: not built', () async {
      expect((await prepareSwap(deps: deps(OneClick(), Sender()), accountUuid: null, request: incoming(usdcBase))).$2,
          contains('No account'));
      expect(
          (await prepareSwap(deps: deps(OneClick(), Sender(), hardware: true), accountUuid: 'a', request: incoming(usdcBase))).$2,
          contains('hardware'));
      expect(
          (await prepareSwap(
                  deps: deps(OneClick(), Sender(feeError: StateError('insufficient balance'))),
                  accountUuid: 'a',
                  request: incoming(usdcBase)))
              .$2,
          startsWith('Not enough spendable ZEC'));
    });

    test("the provider's answer is never the reason: Vizor's own words, on one line", () async {
      const body = '{"message":"Internal: solver-7 rejected 0xSECRET","statusCode":400}';
      for (final code in [400, 401, 429, 500, 503]) {
        final answer = OneClickHttpResponse(statusCode: code, body: body);
        for (final t in [OneClick(quoteAnswer: answer), OneClick(tokensAnswer: answer)]) {
          final (p, why) = await prepareSwap(deps: deps(t, Sender()), accountUuid: 'a', request: incoming(usdcBase));
          expect(p, isNull);
          expect(why, isNotEmpty);
          for (final raw in ['{', 'solver-7', 'SECRET', 'Exception', '\n']) {
            expect(why, isNot(contains(raw)), reason: '$code');
          }
          // The reason the app is sent (CONNECT §6.3): at most 200 bytes.
          expect(why!.length, lessThanOrEqualTo(200));
        }
      }
    });

    test('the provider naming a cause the person can act on keeps that cause', () async {
      const low = OneClickHttpResponse(
          statusCode: 400, body: '{"message":"Amount is too low for bridge, try at least 100000"}');
      final (_, why) = await prepareSwap(
          deps: deps(OneClick(quoteAnswer: low), Sender()), accountUuid: 'a', request: incoming(usdcBase));
      expect(why, startsWith('Amount is too low for this payment.'));
    });
  });

  group('over the core and a mailbox', () {
    TestMailbox? mailbox;
    setUpAll(() async {
      if (zc.isEmpty) return;
      loadZeconnectLibrary(hostLibraryPath: '$zc/ffi/target/debug/libzeconnect_ffi.dylib');
      markZeconnectLoadedForTest();
      mailbox = await startTestMailbox('$zc/mailbox/target/debug/zeconnect-mailbox', port);
    });
    tearDownAll(() => mailbox?.kill());

    (ProviderContainer, ZeconnectHub) open(TestSecrets s) {
      final p = Provider<ZeconnectHub>((ref) {
        final hub = ZeconnectHub(ref, secrets: s, httpClient: directMailboxClient, ledger: FakeLedger());
        ref.onDispose(hub.dispose);
        return hub;
      });
      final c = ProviderContainer(overrides: [rpcEndpointProvider.overrideWith(MainRpc.new)]);
      return (c, c.read(p));
    }

    Future<void> pollUntil(ZeconnectHub hub, bool Function() done) async {
      for (var i = 0; i < 100 && !done(); i++) {
        await hub.connector!.poll();
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(done(), isTrue);
    }

    Future<(ProviderContainer, ZeconnectHub, TestApp)> paired(TestSecrets secrets) async {
      final app = TestApp(mailbox!.route, now);
      final (c, hub) = open(secrets);
      expect(await hub.pair(await app.offer()), isA<Done<String>>());
      for (var i = 0; i < 100 && !await app.acceptMsg1(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await pollUntil(hub, () => hub.connector!.phase == WalletPhase.confirming);
      expect(await hub.confirm('acct-1'), isA<Done<void>>());
      expect(app.wallet!.swaps, isTrue);
      return (c, hub, app);
    }

    Future<IncomingSwapRequest> receive(ZeconnectHub hub, TestApp app, SwapPaymentSpec s) async {
      final id = await app.requestSwap(s);
      bool has() => hub.connector!.swapRequests.any((r) => hexOf(r.requestId) == hexOf(id));
      await pollUntil(hub, has);
      return hub.connector!.swapRequests.firstWhere((r) => hexOf(r.requestId) == hexOf(id));
    }

    Future<SwapPaymentResult> result(TestApp app) async {
      final ev = await app.nextEvent(tries: 100);
      return (ev! as EventSwapPaymentResult).result;
    }

    test('swaps are declared on mainnet only, where the swap service runs', () {
      expect(vizorHello(Network.main).swaps, isTrue);
      expect(vizorHello(Network.test).swaps, isFalse);
      expect(vizorHello(Network.regtest).swaps, isFalse);
      expect(vizorHello(Network.test).walletName, 'zeconnect test wallet');
    });

    test('an honest swap is answered broadcast with its deposit', () async {
      final (c, hub, app) = await paired(TestSecrets());
      final r = await receive(hub, app, usdcBase);
      final t = OneClick();
      final s = Sender(result: const SwapDepositBroadcastResult(txHash: explorer, status: SwapDepositBroadcastStatus.broadcasted));
      final d = deps(t, s);
      final (p, why) = await prepareSwap(deps: d, accountUuid: hub.accountUuid, request: r);
      expect(why, isNull);
      final end = await paySwapAndAnswer(deps: d, hub: hub, p: p!);
      expect(end.answer, isA<Broadcast>());
      expect(end.told, isTrue);
      expect(s.sent.single.sellAmountBaseUnits, BigInt.from(150000000));
      // The deposit was told to 1Click; that call failing changed nothing.
      expect(t.posts.map((e) => e.$1), ['/v0/quote', '/v0/deposit/submit']);
      expect(t.posts.last.$2['txHash'], explorer);
      final res = await result(app);
      expect(res.status, ResultStatus.broadcast);
      expect(hexOf(res.txid), explorer);
      expect((res.provider, res.depositAddress, res.depositMemo, res.reference, res.reason),
          ('near-intents', depositAddress, '', 'corr-1', ''));
      expect((await hub.records.load())[r.requestId]!.state, RecordState.broadcast);
      expect(hub.connector!.swapRequests, isEmpty);
      c.dispose();
    }, timeout: const Timeout(Duration(minutes: 2)), skip: skipNoZc);

    test('wrong chain is not built; declined is declined; neither carries a deposit', () async {
      final (c, hub, app) = await paired(TestSecrets());
      final wrong = await receive(hub, app,
          const SwapPaymentSpec(zat: 5000, asset: arbUsdc, recipient: recipient, label: '', expires: 0));
      final (p, why) = await prepareSwap(deps: deps(OneClick(), Sender()), accountUuid: hub.accountUuid, request: wrong);
      expect(p, isNull);
      await hub.answerSwap(wrong.requestId, NotBuilt(why!));
      var res = await result(app);
      expect(res.status, ResultStatus.notBuilt);
      expect(res.reason, contains('eip155:42161'));
      expect((res.provider, res.depositAddress), ('', ''));

      final dec = await receive(hub, app, usdcBase);
      await hub.answerSwap(dec.requestId, const Declined());
      res = await result(app);
      expect(res.status, ResultStatus.declined);
      expect(res.txid.every((b) => b == 0), isTrue);
      expect((await hub.records.load())[dec.requestId]!.state, RecordState.declined);
      c.dispose();
    }, timeout: const Timeout(Duration(minutes: 2)), skip: skipNoZc);

    test('failure after signing is built, not sent, with the deposit; so is an uncertain broadcast', () async {
      final (c, hub, app) = await paired(TestSecrets());
      final r1 = await receive(hub, app, usdcBase);
      final d1 = deps(OneClick(), Sender(error: StateError('ZEC deposit broadcast returned no txid')));
      final (p1, _) = await prepareSwap(deps: d1, accountUuid: hub.accountUuid, request: r1);
      final a1 = await paySwapAndAnswer(deps: d1, hub: hub, p: p1!);
      expect(a1.answer, isA<BuiltUnsent>());
      var res = await result(app);
      expect(res.status, ResultStatus.builtUnsent);
      expect(res.txid.every((b) => b == 0), isTrue);
      expect((res.provider, res.depositAddress), ('near-intents', depositAddress));
      expect(res.reason, isNot(contains('returned no txid')));
      expect(res.reason, contains('before paying again'));

      final r2 = await receive(hub, app, usdcBase);
      final d2 = deps(OneClick(), Sender(result: const SwapDepositBroadcastResult(
          txHash: explorer, status: SwapDepositBroadcastStatus.pendingBroadcast, message: 'timed out')));
      final (p2, _) = await prepareSwap(deps: d2, accountUuid: hub.accountUuid, request: r2);
      expect((await paySwapAndAnswer(deps: d2, hub: hub, p: p2!)).answer, isA<BuiltUnsent>());
      res = await result(app);
      expect(res.status, ResultStatus.builtUnsent);
      expect(hexOf(res.txid), explorer);
      expect(res.reason, 'timed out');
      expect(res.depositAddress, depositAddress);
      c.dispose();
    }, timeout: const Timeout(Duration(minutes: 2)), skip: skipNoZc);

    test('a quote that expired before approval is not built and nothing is sent', () async {
      final (c, hub, app) = await paired(TestSecrets());
      final r = await receive(hub, app, usdcBase);
      final s = Sender(result: const SwapDepositBroadcastResult(txHash: explorer, status: SwapDepositBroadcastStatus.broadcasted));
      // Valid for 7 s: past the 5 s start buffer only after a wait.
      final until = DateTime.now().toUtc().add(const Duration(seconds: 7));
      final d = deps(OneClick(deadline: until.toIso8601String().replaceFirst(RegExp(r'\.\d+Z$'), 'Z')), s);
      final (p, why) = await prepareSwap(deps: d, accountUuid: hub.accountUuid, request: r);
      expect(why, isNull);
      await Future<void>.delayed(const Duration(seconds: 3));
      final a = await paySwapAndAnswer(deps: d, hub: hub, p: p!);
      expect(a.answer, isA<NotBuilt>());
      expect(s.sent, isEmpty);
      final res = await result(app);
      expect(res.status, ResultStatus.notBuilt);
      expect(res.reason, contains('expired'));
      c.dispose();
    }, timeout: const Timeout(Duration(minutes: 2)), skip: skipNoZc);

    test('a restart mid-signing answers built, not sent, with the recorded deposit', () async {
      final secrets = TestSecrets();
      var (c, hub, app) = await paired(secrets);
      final r = await receive(hub, app, usdcBase);
      final undecided = await receive(hub, app, usdcBase);
      const d = SwapDeposit(provider: 'near-intents', depositAddress: depositAddress, reference: 'corr-1');
      await leaveSigning(hub, r, deposit: d);
      c.dispose();

      (c, hub) = open(secrets);
      await hub.ensureOpen();
      final res = await result(app);
      expect(hexOf(res.requestId), hexOf(r.requestId));
      expect(res.status, ResultStatus.builtUnsent);
      expect((res.provider, res.depositAddress, res.reference), ('near-intents', depositAddress, 'corr-1'));
      expect(hub.connector!.swapRequests.map((x) => x.requestIdHex), [undecided.requestIdHex]);
      c.dispose();
    }, timeout: const Timeout(Duration(minutes: 2)), skip: skipNoZc);

    const orchardPayee =
        'u1xsr8tnx5d2ayfzgp09e0x9tt3cyepx3yzsx4nrvv0wezkj4puc9g88pfhq2tswlu779spkwke8vzja6ymgafpqe20uwd7fn8dyvq2hpp';

    /// Closes [hub], changes the saved requests listed under [list] and
    /// opens the wallet again, as a release with other rules leaves it.
    Future<(ProviderContainer, ZeconnectHub)> reopenedWith(
        ProviderContainer c, TestSecrets s, String list, void Function(int, Map<String, dynamic>) change) async {
      c.dispose();
      final j = jsonDecode(utf8.decode(base64Decode(s.m[kZeconnectConnectorKey]!))) as Map<String, dynamic>;
      for (final (i, r) in (j[list] as List).indexed) {
        change(i, r as Map<String, dynamic>);
      }
      s.m[kZeconnectConnectorKey] = base64Encode(utf8.encode(jsonEncode(j)));
      final (c2, hub) = open(s);
      await hub.ensureOpen();
      return (c2, hub);
    }

    test('a restored swap the rules now refuse is never offered, and is answered from the record', () async {
      final secrets = TestSecrets();
      var (c, hub, app) = await paired(secrets);
      final ids = [for (var i = 0; i < 4; i++) (await receive(hub, app, usdcBase)).requestId];
      const d = SwapDeposit(provider: 'near-intents', depositAddress: depositAddress, reference: 'corr-1');
      await leaveSigning(hub, hub.connector!.swapRequests[1], deposit: d);
      // A signing record that lost its deposit: no answer can be sent.
      await hub.records.put(ids[2], const RequestRecord(RecordState.signing));

      (c, hub) = await reopenedWith(c, secrets, 'swapRequests', (i, r) {
        if (i < 3) r['recipient'] = 'has space';
      });
      expect(hub.swapRequests.map((r) => r.requestIdHex), [hexOf(ids[3])]);
      await pollUntil(hub, () => hub.connector!.swapRequests.length == 2);
      final got = <String, SwapPaymentResult>{};
      for (var i = 0; i < 2; i++) {
        final r = await result(app);
        got[hexOf(r.requestId)] = r;
      }
      final unsigned = got[hexOf(ids[0])]!, signing = got[hexOf(ids[1])]!;
      expect((unsigned.status, unsigned.reason), (ResultStatus.notBuilt, refusedSwapReason));
      expect((signing.status, signing.depositAddress), (ResultStatus.builtUnsent, depositAddress));
      expect((await hub.records.load())[ids[0]]!.state, RecordState.notBuilt);
      // The one whose record lost its deposit stays held, unanswered and
      // unseen; the one that still passes opens for the person.
      expect((hub.nextUnsurfaced! as IncomingSwapRequest).requestIdHex, hexOf(ids[3]));
      expect(hub.claimReview(hexOf(ids[3])), isTrue);
      expect(hub.nextUnsurfaced, isNull);
      c.dispose();
    }, timeout: const Timeout(Duration(minutes: 2)), skip: skipNoZc);

    test('a restored payment the rules now refuse: not built when nothing is recorded, else in doubt', () async {
      final secrets = TestSecrets();
      var (c, hub, app) = await paired(secrets);
      final ids = [
        for (var i = 0; i < 3; i++)
          await app.request([PaymentSpec(address: orchardPayee, amountZat: 1000 + i, label: null)])
      ];
      await pollUntil(hub, () => hub.connector!.requests.length == 3);
      await leaveSigning(hub, hub.connector!.requests[1]);
      (c, hub) = await reopenedWith(c, secrets, 'requests', (i, r) {
        if (i < 2) ((r['payments'] as List).single as Map)['address'] = 'not-an-address';
      });
      expect(hub.connector!.requests.map((r) => r.requestIdHex), [hexOf(ids[2])]);
      final got = <String, PaymentResult>{};
      for (var i = 0; i < 100 && got.length < 2; i++) {
        await hub.connector!.poll();
        if (await app.nextEvent(tries: 2) case final EventPaymentResult e) got[hexOf(e.result.requestId)] = e.result;
      }
      expect((got[hexOf(ids[0])]!.status, got[hexOf(ids[0])]!.reason), (ResultStatus.notBuilt, refusedPayeeReason));
      expect(got[hexOf(ids[1])]!.status, ResultStatus.builtUnsent);
      c.dispose();
    }, timeout: const Timeout(Duration(minutes: 2)), skip: skipNoZc);
  });
}
