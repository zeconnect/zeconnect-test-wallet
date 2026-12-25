// l10n-ignore-file: swap requests are shown in English only
/// Paying an app's swap payment request (zeconnect CONNECT §6.6) with
/// Vizor's own swap stack: the NEAR Intents 1Click adapter quotes exactly
/// the request's ZEC (exact input), Vizor's deposit sender pays the
/// deposit, and the §6.3 answer goes back with where the deposit went.
library;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:zeconnect_wallet/zeconnect_wallet.dart' hide PreparedSwap;

import '../../providers/account_provider.dart';
import '../../providers/enhance_pir_provider.dart';
import '../swap/domain/swap_contract.dart';
import '../swap/models/swap_deposit_broadcast_result.dart';
import '../swap/models/swap_message.dart';
import '../swap/providers/swap_deposit_sender.dart';
import '../swap/providers/swap_failure_policy.dart' show swapFailureMessage;
import '../swap/providers/swap_provider_config.dart';
import '../swap/providers/swap_zec_staging_address_service.dart';
import 'zeconnect_hub.dart';
import 'zeconnect_logic.dart';

/// ASCII letters folded to lower case; every other code unit unchanged
/// (SWAP §2 rule 3: an `eip155` address is compared so).
String asciiFold(String s) => String.fromCharCodes([
  for (final c in s.codeUnits) (c >= 0x41 && c <= 0x5A) ? c + 0x20 : c,
]);

/// Whether [s] is 1..=[max] bytes of printable ASCII (`0x21..=0x7E`), the
/// form §6.6 requires of every deposit field sent back.
bool isPrintableAscii(String s, int max) =>
    s.isNotEmpty &&
    s.length <= max &&
    s.codeUnits.every((c) => c >= 0x21 && c <= 0x7E);

/// The CAIP-2 chain id and CAIP-19 asset namespace of the tokens of each
/// 1Click `blockchain` a swap request can name (SWAP §2 rule 3, §2.1).
/// Chain ids:
/// the `eip155` ids of ethereum-lists/chains, the Chain Agnostic namespace
/// profiles of `solana`, `stellar`, `sui` and `aptos`, and SWAP §2.1 for
/// `near`. A chain missing here, Zcash among them, matches no request.
const swapCaipChains = <String, (String, String)>{
  'eth': ('eip155:1', 'erc20'),
  'arb': ('eip155:42161', 'erc20'),
  'avax': ('eip155:43114', 'erc20'),
  'base': ('eip155:8453', 'erc20'),
  'bsc': ('eip155:56', 'erc20'),
  'gnosis': ('eip155:100', 'erc20'),
  'monad': ('eip155:143', 'erc20'),
  'op': ('eip155:10', 'erc20'),
  'pol': ('eip155:137', 'erc20'),
  'xlayer': ('eip155:196', 'erc20'),
  'sol': ('solana:5eykt4UsFv8P8NJdTREpY1vzqKqZKvdp', 'token'),
  'near': ('near:mainnet', 'nep141'),
  'sui': ('sui:mainnet', 'coin'),
  'aptos': ('aptos:1', 'aip21'),
  'stellar': ('stellar:pubnet', 'asset'),
};

/// [s] with each `%` escape decoded to its UTF-8 byte (SWAP §2 rule 3), or
/// null when an escape is malformed or the bytes are not UTF-8. The core
/// has already checked the grammar.
String? caipDecoded(String s) {
  try {
    return Uri.decodeComponent(s);
  } on ArgumentError {
    return null;
  } on FormatException {
    return null;
  }
}

/// The CAIP-19 asset reference the provider's [x] has on its own chain, as
/// the namespace of [swapCaipChains] spells it; null when [x] has no
/// address or its chain is not listed. A Stellar asset is `CODE-ISSUER`,
/// its code the symbol and its issuer the address.
String? _caipReference(SwapAsset x) {
  final address = x.contractAddress;
  if (address == null || address.isEmpty) return null;
  return x.chainTicker == 'stellar' ? '${x.symbol}-$address' : address;
}

/// The provider asset the CAIP-19 asset type [asset] names (SWAP §2 rule
/// 3): its chain id and asset namespace those of [swapCaipChains] for the
/// asset's chain, and its decoded asset reference the asset's address,
/// compared exactly except an `eip155` address, compared without ASCII
/// case. Null with the reason unless exactly one distinct asset matches.
(SwapAsset?, String?) matchSwapAsset(List<SwapAsset> assets, String asset) {
  final slash = asset.indexOf('/');
  final colon = slash < 0 ? -1 : asset.indexOf(':', slash);
  final reference = colon < 0 ? null : caipDecoded(asset.substring(colon + 1));
  if (reference == null) {
    return (null, 'The app named the asset in a form the test wallet cannot read.');
  }
  final chain = asset.substring(0, slash);
  final namespace = asset.substring(slash + 1, colon);
  final evm = chain.startsWith('eip155:');
  final found = <String, SwapAsset>{};
  for (final x in assets) {
    if (x == SwapAsset.zec) continue;
    final ids = swapCaipChains[x.chainTicker];
    final ref = _caipReference(x);
    if (ids == null || ref == null) continue;
    if (ids.$1 != chain || ids.$2 != namespace) continue;
    if (evm ? asciiFold(ref) == asciiFold(reference) : ref == reference) {
      found.putIfAbsent(x.identityKey, () => x);
    }
  }
  if (found.length == 1) return (found.values.single, null);
  if (found.isEmpty) {
    return (null, 'NEAR Intents does not carry the asset $asset.');
  }
  return (null, 'NEAR Intents lists the asset $asset more than once.');
}

/// Vizor's own name for [x] and its chain (SWAP §2 rule 6), e.g.
/// `USDC on Base`.
String swapAssetName(SwapAsset x) => '${x.symbol} on ${x.chainLabel}';

/// The provider's name as the answer carries it (§6.6: printable ASCII,
/// no spaces): 'NEAR Intents' -> 'near-intents'.
String swapProviderName(String label) =>
    asciiFold(label.trim()).replaceAll(' ', '-');

/// [zat] as a decimal ZEC amount with no rounding: 150000000 -> "1.5".
/// [zat] is 1..=max_zat, checked by the core (§6.6 rule 2).
String zatDecimalText(int zat) {
  final whole = zat ~/ 100000000;
  final frac = (zat % 100000000).toString().padLeft(8, '0');
  final trimmed = frac.replaceFirst(RegExp(r'0+$'), '');
  return trimmed.isEmpty ? '$whole' : '$whole.$trimmed';
}

/// What [q] delivers to the recipient, as the answer carries it (SWAP §2
/// `quoted`): the amount the review shows, without its symbol. Empty when it
/// is not an amount the answer can carry.
String quotedAmountText(SwapQuote q) {
  final shown = q.receiveEstimateText;
  final symbol = ' ${q.receiveAsset.symbol}';
  if (!shown.endsWith(symbol)) return '';
  final amount = shown.substring(0, shown.length - symbol.length);
  // The rule of the answer's own check, over a deposit it otherwise accepts.
  final carried = swapDepositProblem(
    SwapDeposit(provider: '-', depositAddress: '-', quoted: amount),
  );
  return carried == null ? amount : '';
}

/// What paying a swap request needs from Vizor; the riverpod providers in
/// the app, fakes in tests.
class SwapPayDeps {
  const SwapPayDeps({
    required this.provider,
    required this.sender,
    required this.reserveRefundAddress,
    required this.quoteWithRefund,
    required this.isHardwareAccount,
  });

  factory SwapPayDeps.of(WidgetRef ref) => SwapPayDeps(
    provider: ref.read(swapIntentProvider),
    sender: ref.read(swapDepositSenderProvider) as StoppableSwapDepositSender,
    // The refund address Vizor's own swap flow quotes with
    // (swap_state_provider.dart `_prepareReviewAddress`): a one-time swap
    // address on its reserved refund key while NEAR swap privacy is on, a
    // fresh Orchard address otherwise. A software account waits while the
    // setting is unknown.
    reserveRefundAddress: (account) {
      if (ref.read(nearSwapPrivacyProvider) == null &&
          !ref.read(accountProvider.notifier).isHardwareAccount(account)) {
        throw const NearSwapPrivacyUnknownException();
      }
      return ref
          .read(swapZecStagingAddressServiceProvider)
          .prepareForQuote(accountUuid: account);
    },
    // A quote on a refund key is recorded on it before it is returned and
    // carries its index, which the deposit sender funds from
    // (SwapZecStagingAddressService.quote, swap_deposit_sender.dart).
    quoteWithRefund: (account, refund, fetch) => ref
        .read(swapZecStagingAddressServiceProvider)
        .quote(account, refund, fetch),
    isHardwareAccount: (account) =>
        ref
            .read(accountProvider.notifier)
            .hardwareSignerKindForAccount(account) !=
        null,
  );

  final SwapProvider provider;
  final StoppableSwapDepositSender sender;
  final Future<SwapZecStagingAddress> Function(String accountUuid)
  reserveRefundAddress;
  final Future<SwapQuote> Function(
    String accountUuid,
    SwapZecStagingAddress refund,
    FetchSwapQuote fetch,
  )
  quoteWithRefund;
  final bool Function(String accountUuid) isHardwareAccount;
}

/// A quote held for a swap request while the person reviews it.
class PreparedSwap {
  const PreparedSwap({
    required this.request,
    required this.asset,
    required this.accountUuid,
    required this.quote,
    required this.refundAddress,
    required this.feeZat,
    required this.deposit,
  });

  final IncomingSwapRequest request;

  /// The provider asset the request's CAIP-19 identifier resolved to.
  final SwapAsset asset;
  final String accountUuid;
  final SwapQuote quote;
  final String refundAddress;
  final int feeZat;

  /// What the answer reports: provider, deposit address, memo, reference.
  final SwapDeposit deposit;

  int get totalWithFeeZat => request.payment.zat + feeZat;
}

/// Vizor's own words for a failed swap [operation], on one line: shown to the
/// person and sent to the app as the reason, neither of which gets the
/// provider's answer.
String _swapFailureText(SwapFailureOperation operation, Object error) =>
    swapMessageLegacyText(
      swapFailureMessage(operation, error, surface: SwapFailureSurface.pay),
    )!.replaceAll('\n', ' ');

/// Quotes [request] and estimates the deposit's fee, or says why Vizor
/// cannot pay exactly it (answered NotBuilt). Nothing is signed.
Future<(PreparedSwap?, String?)> prepareSwap({
  required SwapPayDeps deps,
  required String? accountUuid,
  required IncomingSwapRequest request,
}) async {
  final spec = request.payment;
  final account = accountUuid;
  if (account == null) return (null, 'No account is set for this app.');
  if (deps.isHardwareAccount(account)) {
    return (null, 'Swaps from apps cannot be signed on a hardware wallet yet.');
  }
  final List<SwapAsset> assets;
  try {
    assets = await deps.provider.listSupportedExternalAssets();
  } on Object catch (e) {
    return (null, _swapFailureText(SwapFailureOperation.tokenList, e));
  }
  final (asset, noMatch) = matchSwapAsset(assets, spec.asset);
  if (asset == null) return (null, noMatch);
  // The recipient as the provider pays it: escapes decoded (rule 3).
  final payee = caipDecoded(spec.recipient);
  if (payee == null) {
    return (null, 'The app named the recipient in a form the test wallet cannot read.');
  }
  final SwapZecStagingAddress refund;
  try {
    refund = await deps.reserveRefundAddress(account);
  } on Object catch (e) {
    debugPrint('zeconnect: refund address not prepared: ${e.runtimeType}');
    return (null, 'The test wallet could not prepare a refund address. Try again.');
  }
  final amountText = zatDecimalText(spec.zat);
  final SwapQuote quote;
  try {
    final plan = refund.toAddressPlan(
      direction: SwapDirection.zecToExternal,
      externalAsset: asset,
      userExternalAddress: payee,
    );
    quote = await deps.quoteWithRefund(
      account,
      refund,
      (beforeSend) => deps.provider.quote(
        plan.toQuoteRequest(
          mode: SwapQuoteMode.exactInput,
          // The adapter quotes from amountText; amount is its non-zero check.
          amount: spec.zat / 100000000,
          amountText: amountText,
          beforeSend: beforeSend,
        ),
      ),
    );
  } on Object catch (e) {
    return (null, _swapFailureText(SwapFailureOperation.quote, e));
  }
  // §6.6 rule 5: exactly zat in, the asset asked for out, no memo Vizor's
  // deposit sender cannot carry.
  if (quote.sellAsset != SwapAsset.zec ||
      quote.mode != SwapQuoteMode.exactInput ||
      quote.sellAmountBaseUnits != BigInt.from(spec.zat)) {
    return (null, 'NEAR Intents quoted another amount than the request.');
  }
  if (quote.receiveAsset.identityKey != asset.identityKey) {
    return (null, 'NEAR Intents quoted another asset than the request.');
  }
  final memo = quote.depositInstruction.memo ?? '';
  if (memo.isNotEmpty) {
    return (null, 'This deposit needs a memo, which the test wallet cannot send yet.');
  }
  final address = quote.depositInstruction.address;
  if (!isPrintableAscii(address, 128)) {
    return (null, 'NEAR Intents gave no usable deposit address.');
  }
  final providerName = swapProviderName(quote.providerLabel);
  if (!isPrintableAscii(providerName, 64)) {
    return (null, 'The provider name cannot be reported to the app.');
  }
  final correlation = quote.providerQuoteId ?? '';
  final deadline = quote.actionDeadline;
  if (deadline != null && !DateTime.now().toUtc().isBefore(deadline)) {
    return (null, 'The quote expired before it could be shown.');
  }
  final int fee;
  try {
    fee = (await deps.sender.estimateZecDepositFee(
      accountUuid: account,
      quote: quote,
    )).toInt();
  } on Object catch (e) {
    return (null, _swapFailureText(SwapFailureOperation.sendZecDeposit, e));
  }
  return (
    PreparedSwap(
      request: request,
      asset: asset,
      accountUuid: account,
      quote: quote,
      refundAddress: refund.address,
      feeZat: fee,
      deposit: SwapDeposit(
        provider: providerName,
        depositAddress: address,
        reference: isPrintableAscii(correlation, 128) ? correlation : '',
        quoted: quotedAmountText(quote),
      ),
    ),
    null,
  );
}

/// Pays [p]'s deposit and answers the app ([ZeconnectHub.pay]). A session or
/// a quote that ends before the spending key is read stops it (§5.4, SWAP §2
/// rule 6); any other failure of the deposit sender is answered builtUnsent,
/// since the sender does not say whether it stopped before or after signing
/// (§6.3, in doubt).
Future<PayEnd> paySwapAndAnswer({
  required SwapPayDeps deps,
  required ZeconnectHub hub,
  required PreparedSwap p,
}) async {
  final id = p.request.requestId;
  // A quote that expired while the screen was open is not paid: the
  // provider would refund the deposit instead of paying the recipient.
  final deadline = p.quote.actionDeadline;
  bool expired() =>
      deadline != null && !DateTime.now().toUtc().isBefore(deadline);
  if (expired()) {
    if (hub.signingBar(id) case final bar?) return PayEnd.notSigned(bar);
    return PayEnd(
      _quoteExpired,
      told: hub.reaches(await hub.answerSwap(id, _quoteExpired)),
    );
  }
  return hub.pay(
    p.request,
    (window) => _deposit(deps, hub, p, window, expired),
    outputs: [(p.deposit.depositAddress, p.request.payment.zat)],
    notRecorded: (_) =>
        'The test wallet could not record the request, so nothing was sent.',
    deposit: p.deposit,
  );
}

const _quoteExpired = NotBuilt('The quote expired before approval; ask again.');

/// What became of [p]'s deposit: null when the session ended before it was
/// signed.
Future<Answer?> _deposit(
  SwapPayDeps deps,
  ZeconnectHub hub,
  PreparedSwap p,
  SigningWindow window,
  bool Function() expired,
) async {
  final id = p.request.requestIdHex;
  var tooLate = false;
  final SwapDepositBroadcastResult sent;
  try {
    sent = await deps.sender.sendZecDeposit(
      accountUuid: p.accountUuid,
      quote: p.quote,
      // The deposit is proposed after [window] was recorded: one that could
      // be mined after it is not signed.
      maySign: () async {
        if (!hub.holds(id) || expired()) return false;
        tooLate = !await hub.endsWithin(window);
        return !tooLate && hub.holds(id) && !expired();
      },
    );
  } on SwapDepositNotSigned {
    if (!hub.holds(id)) return null;
    return tooLate
        ? const NotBuilt(
            'The deposit was not signed in time, so nothing was sent.',
          )
        : _quoteExpired;
  } on Object catch (e) {
    debugPrint('zeconnect: swap deposit failed: $e');
    return answerForSend(
      SendEnd.storedNotSent,
      reason:
          'The test wallet stopped while sending the deposit. Check its history before '
          'paying again.',
    );
  }
  if (!sent.isCertain) {
    return answerForSend(
      SendEnd.storedNotSent,
      txid: sent.txHash,
      reason: sent.message ?? sent.status,
    );
  }
  // Vizor's swap flow tells 1Click of a certain broadcast; a failure here
  // does not change what was sent.
  try {
    await deps.provider.submitDepositTransaction(
      depositAddress: p.deposit.depositAddress,
      txHash: sent.txHash,
    );
  } on Object catch (e) {
    debugPrint('zeconnect: deposit submit to the provider failed: $e');
  }
  return answerForSend(SendEnd.broadcast, txid: sent.txHash);
}
