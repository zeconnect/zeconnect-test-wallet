/// Paying an app's request with Vizor's own send path: one proposal for the
/// whole ZIP 321 request, Vizor's broadcast leg, and the §6.3 answer.
library;

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:zeconnect_wallet/zeconnect_wallet.dart'
    hide outputsMismatch, PreparedPayment;

import '../../core/l10n/l10n.dart';
import '../../core/storage/wallet_paths.dart';
import '../../providers/account_provider.dart';
import '../../providers/rpc_endpoint_provider.dart';
import '../../providers/sync_provider.dart';
import '../../rust/api/sync.dart' as rust_sync;
import '../send/services/send_flow.dart';
import 'zeconnect_hub.dart';
import 'zeconnect_logic.dart';
import 'zeconnect_regtest.dart';

/// A proposal held for a request while the person reviews it.
class PreparedPayment {
  const PreparedPayment({
    required this.request,
    required this.accountUuid,
    required this.sendFlowId,
    required this.proposal,
    required this.payments,
  });

  final IncomingRequest request;

  /// What [proposal] pays, from the same reading of the request.
  final List<ReviewPayment> payments;
  final String accountUuid;
  final String sendFlowId;
  final rust_sync.ProposalResult proposal;

  int get feeZat => proposal.feeZatoshi.toInt();
  int get totalZat => payments.fold(0, (s, p) => s + p.amountZat);
  int get totalWithFeeZat => totalZat + feeZat;
}

/// What the review shows of a request for [requested], from Vizor's own
/// reading of it, or why the whole request is refused: it reads as other
/// payments, or it carries a memo or a message that cannot be shown (§6.2
/// rules 6 and 13).
(List<ReviewPayment>?, String?) reviewPayments(
  AppLocalizations l10n,
  List<CheckedPayment> requested,
  List<rust_sync.PaymentUriOutput> read,
) {
  String? text(String? s) => s == null || s.isEmpty ? null : s;
  final public = {
    for (final p in requested)
      if (p.transparent) p.address,
  };
  final shown = <ReviewPayment>[];
  for (final o in read) {
    if (o.memoHex != null || !isShownText(o.memo ?? '', lineFeed: true)) {
      return (null, l10n.zeconnectMemoUnshown);
    }
    if (!isShownText(o.message ?? '')) {
      return (null, l10n.zeconnectMessageUnshown);
    }
    shown.add(
      ReviewPayment(
        address: o.address,
        amountZat: o.zatoshi.toInt(),
        label: o.label,
        memo: text(o.memo),
        message: text(o.message),
        transparent: public.contains(o.address),
      ),
    );
  }
  final mismatch = outputsMismatch(requested, shown);
  return mismatch == null ? (shown, null) : (null, mismatch);
}

/// Proposes one transaction for [request], or says why Vizor cannot build
/// exactly it (answered NotBuilt). Nothing is signed.
///
/// Vizor's own ZIP 321 reader must read the request as the same payments the
/// core checked, or the transaction would pay something other than what the
/// person is shown (§6.2 rule 9).
Future<(PreparedPayment?, String?)> preparePayment({
  required WidgetRef ref,
  required ZeconnectHub hub,
  required IncomingRequest request,
}) async {
  final l10n = _sendStrings(ref);
  final account = hub.accountUuid;
  if (account == null) return (null, l10n.zeconnectNoAccount);
  if (ref.read(accountProvider.notifier).hardwareSignerKindForAccount(account) !=
      null) {
    return (null, l10n.zeconnectHardwareWalletUnsupported);
  }
  var uri = request.uri;
  var payments = request.payments;
  if (zeconnectRegtestBridge(ref.read(rpcEndpointProvider).networkName)) {
    final bridged = regtestUri(uri, [for (final p in payments) p.address]);
    if (bridged == null) {
      return (null, l10n.zeconnectRegtestSaplingOnly);
    }
    uri = bridged;
    payments = [
      for (final p in payments)
        CheckedPayment(
          address: saplingTestToRegtest(p.address)!,
          amountZat: p.amountZat,
          label: p.label,
          memo: p.memo,
          message: p.message,
        ),
    ];
  }
  final List<ReviewPayment> shown;
  try {
    final (read, why) = reviewPayments(
      l10n,
      payments,
      await rust_sync.paymentUriOutputs(paymentUri: uri),
    );
    if (read == null) return (null, why);
    shown = read;
  } on Object catch (e) {
    return (null, l10n.zeconnectRequestUnreadable('$e'));
  }
  final flow = 'zeconnect-${DateTime.now().microsecondsSinceEpoch}';
  try {
    final proposal = await ref
        .read(syncProvider.notifier)
        .runWithAuthoritativeSpendable(
          accountUuid: account,
          operation: () async => rust_sync.proposeSendMulti(
            dbPath: await getWalletDbPath(),
            network: ref.read(rpcEndpointProvider).networkName,
            accountUuid: account,
            sendFlowId: flow,
            paymentUri: uri,
          ),
        );
    return (
      PreparedPayment(
        request: request,
        accountUuid: account,
        sendFlowId: flow,
        proposal: proposal,
        payments: shown,
      ),
      null,
    );
  } on Object catch (e) {
    return (null, '$e');
  }
}

/// Releases a prepared proposal without signing it.
Future<void> releasePayment(WidgetRef ref, PreparedPayment p) async {
  await discardSendProposal(
    proposalId: p.proposal.proposalId,
    sendFlowId: p.sendFlowId,
    logContext: 'zeconnect(release)',
    syncNotifier: ref.read(syncProvider.notifier),
    accountUuid: p.accountUuid,
  );
}

/// Signs and broadcasts [p] with Vizor's broadcast leg and answers the app
/// ([ZeconnectHub.pay]). A session that ends before the spending key is read
/// stops it (§5.4).
Future<PayEnd> payAndAnswer({
  required WidgetRef ref,
  required ZeconnectHub hub,
  required PreparedPayment p,
}) {
  final l10n = _sendStrings(ref);
  return hub.pay(
    p.request,
    (_) => _broadcast(ref, hub, p, l10n),
    outputs: [for (final o in p.payments) (o.address, o.amountZat)],
    notRecorded: (e) => l10n.zeconnectRequestNotRecorded('$e'),
    release: () => releasePayment(ref, p),
  );
}

/// What became of [p]: null when the session ended before it was signed.
Future<Answer?> _broadcast(
  WidgetRef ref,
  ZeconnectHub hub,
  PreparedPayment p,
  AppLocalizations l10n,
) async {
  final id = p.request.requestIdHex;
  try {
    final outcome = await runSendBroadcast(
      ref: ref,
      l10n: l10n,
      args: SendReviewArgs(
        proposalId: p.proposal.proposalId,
        sendFlowId: p.sendFlowId,
        proposalAccountUuid: p.accountUuid,
        // Display metadata only; execution reads the proposal.
        address: '${p.request.payments.length} recipients', // l10n-ignore: not shown; isPaymentRequest skips the recent-recipient record, the only reader
        addressType: 'unified',
        amountZatoshi: BigInt.from(p.totalZat),
        feeZatoshi: p.proposal.feeZatoshi,
        needsSaplingParams: p.proposal.needsSaplingParams,
        isPaymentRequest: true,
      ),
      confirmSaplingParamsDownload: () async => true,
      shouldAbort: () async => !hub.holds(id),
    );
    // Aborted before anything was stored, and the proposal released.
    if (outcome.phase == SendBroadcastPhase.aborted && !hub.holds(id)) {
      return null;
    }
    return switch (outcome.phase) {
      SendBroadcastPhase.succeeded => answerForSend(
        SendEnd.broadcast,
        txid: outcome.txid,
      ),
      SendBroadcastPhase.pendingBroadcast => answerForSend(
        SendEnd.storedNotSent,
        txid: outcome.txid,
        reason: outcome.statusMessage ?? '',
      ),
      // runSendBroadcast reports failed or aborted only before Vizor's
      // execute call stored a transaction (send_flow.dart: once one is
      // stored the outcome is succeeded or pendingBroadcast).
      SendBroadcastPhase.failed || SendBroadcastPhase.aborted => answerForSend(
        SendEnd.beforeSigning,
        reason: outcome.error ?? l10n.zeconnectTransactionNotBuilt,
      ),
    };
  } on Object catch (e) {
    debugPrint('zeconnect: broadcast leg threw: $e');
    // Signing may have started: in doubt (§6.3).
    return answerForSend(
      SendEnd.storedNotSent,
      reason: l10n.zeconnectStoppedWhileSending('$e'),
    );
  }
}

/// The strings the broadcast and the answer's reason are written in: the
/// screen's own locale while it is mounted, English once it is not.
AppLocalizations _sendStrings(WidgetRef ref) {
  final context = ref.context;
  if (context.mounted) {
    // Read without depending on Localizations: preparePayment runs from the
    // review screen's initState, where no dependency may be registered.
    final locale = context
        .findAncestorWidgetOfExactType<Localizations>()
        ?.locale;
    if (locale != null && AppLocalizations.delegate.isSupported(locale)) {
      return lookupAppLocalizations(locale);
    }
  }
  return lookupAppLocalizations(const Locale('en'));
}
