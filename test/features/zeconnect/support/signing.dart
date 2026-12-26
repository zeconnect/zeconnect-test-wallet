// What a hub is given of the wallet in tests, and a request left being signed.
import 'dart:async';

import 'package:zcash_wallet/src/features/zeconnect/zeconnect_hub.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_ledger.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_logic.dart';
import 'package:zeconnect_wallet/zeconnect_wallet.dart'
    show Answer, IncomingRequest, IncomingSwapRequest, MinedPayment, PendingRequest, SwapDeposit;

/// A wallet's scanned state, set by the test. [paying] refuses what the
/// Rust query refuses (`transactions_paying`): no outputs.
class FakeLedger implements ZeconnectLedger {
  int scanned = 1000;

  /// The answer of [latestExpiry]; null while it is not known.
  int? expiry = 1240;

  /// Runs before each [latestExpiry].
  Future<void> Function()? onExpiry;
  bool complete = true;
  Map<String, HistoryTx> transactions = {};
  List<MinedPayment> mined = [];

  /// Thrown by [paying] when set.
  Object? unreadable;
  final asked = <(String, List<(String, int)>, int)>[];

  @override
  Future<Map<String, HistoryTx>> history(String account) async => transactions;
  @override
  bool fullyScanned(String account) => complete;
  @override
  Future<int> scannedTo() async => scanned;
  @override
  Future<int> latestExpiry() async {
    await onExpiry?.call();
    return expiry ?? (throw StateError('no chain tip'));
  }

  @override
  Future<List<MinedPayment>> paying(String account, List<(String, int)> outputs, {required int above}) async {
    if (outputs.isEmpty) throw StateError('no outputs');
    if (unreadable case final e?) throw e;
    asked.add((account, outputs, above));
    return [for (final t in mined) if (t.height > above) t];
  }
}

/// What the transaction for [r] pays.
List<(String, int)> outputsOf(PendingRequest r, SwapDeposit? deposit) => switch (r) {
  IncomingRequest(:final payments) => [for (final p in payments) (p.address, p.amountZat)],
  IncomingSwapRequest(:final payment) => [(deposit!.depositAddress, payment.zat)],
};

/// Pays [r] through [hub] with [send] in place of Vizor's send.
Future<PayEnd> payWith(
  ZeconnectHub hub,
  PendingRequest r,
  Future<Answer?> Function(SigningWindow window) send, {
  SwapDeposit? deposit,
  Future<void> Function()? release,
}) => hub.pay(
  r,
  send,
  outputs: outputsOf(r, deposit),
  notRecorded: (e) => 'not recorded: $e',
  release: release,
  deposit: deposit,
);

/// Leaves [r] being signed, as a process that dies there does.
Future<void> leaveSigning(ZeconnectHub hub, PendingRequest r, {SwapDeposit? deposit}) async {
  final began = Completer<void>();
  final end = payWith(hub, r, (_) {
    began.complete();
    return Completer<Answer?>().future;
  }, deposit: deposit);
  await Future.any([began.future, end.then((e) => throw StateError('signing never began: ${e.answer} ${e.bar}'))]);
}
