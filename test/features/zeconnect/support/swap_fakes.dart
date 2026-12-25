// Fakes shared by the zeconnect swap tests: a 1Click transport in the
// shape the in-tree adapter reads (near_intents_one_click_swap_adapter.dart
// quote, tokens and deposit-submit calls, and its test fixture) and a
// deposit sender that records what it was asked to send.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:zcash_wallet/src/core/config/rpc_endpoint_config.dart';
import 'package:zcash_wallet/src/features/swap/domain/swap_contract.dart';
import 'package:zcash_wallet/src/features/swap/integrations/near_intents/near_intents_one_click_swap_adapter.dart';
import 'package:zcash_wallet/src/features/swap/models/swap_deposit_broadcast_result.dart';
import 'package:zcash_wallet/src/features/swap/providers/swap_deposit_sender.dart';
import 'package:zcash_wallet/src/features/swap/providers/swap_zec_staging_address_service.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_swap.dart';
import 'package:zcash_wallet/src/providers/rpc_endpoint_provider.dart';
import 'package:zeconnect_wallet/zeconnect_wallet.dart';

const recipient = '0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed';
const refund = 'u1refundorchard';
const depositAddress = 't1ZGyMmS4GN1CmUixCXrKgpfB7RuUDGsrRe';
// The v4 testnet vector of CONNECT §6.3, explorer byte order.
const explorer =
    '64f0bd7fe30ce23753358fe3a2dc835b8fba9c0274c4e2c54a6f73114cb55639';

const baseUsdcId = 'nep141:base-0x833589fcd6edb6e08f4c7c32d4f71b54bda02913.omft.near';
const ethUsdcId = 'nep141:eth-0xa0b86991c6218b36c1d19d4a2e9eb0ce3606eb48.omft.near';

const nearUsdcId = 'nep141:17208628f84f5d6ad33f0da3bbbeb27ffcb398eac501a31bd6ad2011e36133a1';

// USDC as a swap request names it (SWAP §2 rule 3): CAIP-19 ids.
const baseUsdc = 'eip155:8453/erc20:0x833589fcd6edb6e08f4c7c32d4f71b54bda02913';
const ethUsdc = 'eip155:1/erc20:0xa0b86991c6218b36c1d19d4a2e9eb0ce3606eb48';
const arbUsdc = 'eip155:42161/erc20:0xaf88d065e77c8cc2239327c5edb3a432268e5831';
const nearUsdc = 'near:mainnet/nep141:17208628f84f5d6ad33f0da3bbbeb27ffcb398eac501a31bd6ad2011e36133a1';

// Rows of a captured GET /v0/tokens answer, prices fixed.
const tokens = [
  {'assetId': 'nep141:zec.omft.near', 'decimals': 8, 'blockchain': 'zec', 'symbol': 'ZEC', 'price': '40'},
  {'assetId': ethUsdcId, 'decimals': 6, 'blockchain': 'eth', 'symbol': 'USDC', 'price': '1',
   'contractAddress': '0xa0b86991c6218b36c1d19d4a2e9eb0ce3606eb48'},
  {'assetId': baseUsdcId, 'decimals': 6, 'blockchain': 'base', 'symbol': 'USDC', 'price': '1',
   'contractAddress': '0x833589fcd6edb6e08f4c7c32d4f71b54bda02913'},
  {'assetId': nearUsdcId, 'decimals': 6, 'blockchain': 'near', 'symbol': 'USDC', 'price': '1',
   'contractAddress': '17208628f84f5d6ad33f0da3bbbeb27ffcb398eac501a31bd6ad2011e36133a1'},
];

/// 1Click as the adapter reads it: GET /v0/tokens, POST /v0/quote (echoing
/// the request, quoting [amountIn] or the requested amount, valid until
/// [deadline] or the requested deadline), POST /v0/deposit/submit (500).
/// Anything else is refused.
class OneClick implements OneClickApiTransport {
  OneClick({this.amountIn, this.depositMemo, this.deadline, this.tokensAnswer, this.quoteAnswer});

  /// What GET /v0/tokens and POST /v0/quote answer instead, when given.
  final OneClickHttpResponse? tokensAnswer;
  final OneClickHttpResponse? quoteAnswer;
  final String? amountIn;
  final String? depositMemo;
  final String? deadline;
  final posts = <(String, Map<String, Object?>)>[];

  @override
  Future<OneClickHttpResponse> get(Uri uri, {Map<String, String> headers = const {}}) async {
    if (uri.path != '/v0/tokens') throw StateError('unexpected GET ${uri.path}');
    return tokensAnswer ?? OneClickHttpResponse(statusCode: 200, body: jsonEncode(tokens));
  }

  @override
  Future<OneClickHttpResponse> post(Uri uri, {Map<String, String> headers = const {}, Map<String, Object?>? body}) async {
    posts.add((uri.path, body!));
    switch (uri.path) {
      case '/v0/quote':
        if (quoteAnswer case final a?) return a;
        final inBase = amountIn ?? body['amount']! as String;
        final until = deadline ?? body['deadline'];
        return OneClickHttpResponse(statusCode: 200, body: jsonEncode({
          'correlationId': 'corr-1',
          'timestamp': DateTime.now().toUtc().toIso8601String(),
          'signature': 'sig',
          'quoteRequest': {...body, 'deadline': until, 'appFees': <Object>[]},
          'quote': {
            'amountIn': inBase,
            'amountInFormatted': zatDecimalText(int.parse(inBase)),
            'amountOut': '60000000',
            'amountOutFormatted': '60',
            'minAmountOut': '59400000',
            'timeEstimate': 120,
            'depositAddress': depositAddress,
            'depositMemo': depositMemo,
            'deadline': until,
            'timeWhenInactive': until,
          },
        }));
      case '/v0/deposit/submit':
        return const OneClickHttpResponse(statusCode: 500, body: '{"message":"not modelled"}');
    }
    throw StateError('unexpected POST ${uri.path}');
  }
}

/// Records what it was asked to send; returns [result] or throws [error].
class Sender implements StoppableSwapDepositSender {
  Sender({this.result, this.error, this.feeError, this.proposing, this.signing});
  final SwapDepositBroadcastResult? result;
  final Object? error;
  final Object? feeError;

  /// Awaited before `maySign` is asked, and after it, as the deposit is
  /// proposed and then signed and broadcast.
  final Future<void> Function()? proposing;
  final Future<void> Function()? signing;
  final sent = <SwapQuote>[];

  @override
  Future<BigInt> estimateZecDepositFee({required String accountUuid, required SwapQuote quote}) async {
    if (feeError != null) throw feeError!;
    return BigInt.from(15000);
  }

  @override
  Future<SwapDepositBroadcastResult> sendZecDeposit({
    required String accountUuid,
    required SwapQuote quote,
    FutureOr<bool> Function()? maySign,
  }) async {
    await proposing?.call();
    if (await maySign?.call() == false) throw const SwapDepositNotSigned();
    sent.add(quote);
    await signing?.call();
    if (error != null) throw error!;
    return result!;
  }
}

/// [refundIndex] set: the refund address is a one-time swap address on that
/// reserved refund key, and the quote comes back carrying it, as
/// SwapZecStagingAddressService.quote returns it; [quotedWith] records the
/// refund address each quote was asked for under.
SwapPayDeps deps(OneClick t, Sender s, {bool hardware = false, BigInt? refundIndex, List<SwapZecStagingAddress>? quotedWith}) => SwapPayDeps(
  provider: NearIntentsOneClickSwapAdapter(transport: t),
  sender: s,
  reserveRefundAddress: (_) async => SwapZecStagingAddress(address: refund, refundIndex: refundIndex),
  quoteWithRefund: (_, address, fetch) async {
    quotedWith?.add(address);
    final q = await fetch(null);
    final index = address.refundIndex;
    return index == null ? q : SwapQuote.withLocalIdentity(q, swapRefundIndex: index);
  },
  isHardwareAccount: (_) => hardware,
);

const usdcBase = SwapPaymentSpec(zat: 150000000, asset: baseUsdc, recipient: recipient, label: 'Ana', expires: 0);

IncomingSwapRequest incoming(SwapPaymentSpec s) => IncomingSwapRequest(Uint8List(16)..[0] = 7, s);

class TestRpc extends RpcEndpointNotifier {
  @override
  RpcEndpointConfig build() =>
      const RpcEndpointConfig(networkName: 'test', lightwalletdUrl: 'https://rpc.example:443');
}

/// Mainnet, the one network a swap is declared on (vizorHello).
class MainRpc extends RpcEndpointNotifier {
  @override
  RpcEndpointConfig build() =>
      const RpcEndpointConfig(networkName: 'main', lightwalletdUrl: 'https://rpc.example:443');
}

class TestSecrets implements SecretStrings {
  final m = <String, String>{};
  @override
  Future<String?> read(String key) async => m[key];
  @override
  Future<void> write(String key, String value) async => m[key] = value;
  @override
  Future<void> delete(String key) async => m.remove(key);
}


