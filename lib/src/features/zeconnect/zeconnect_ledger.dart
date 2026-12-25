/// What a paired app's request is held against in Vizor's own scanned state:
/// its history, how far it is scanned, and what it paid. Nothing here asks a
/// server.
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:zeconnect_wallet/zeconnect_wallet.dart'
    show HistoryTx, MinedPayment;

import '../../core/storage/wallet_paths.dart';
import '../../providers/rpc_endpoint_provider.dart';
import '../../providers/sync_provider.dart';
import '../../rust/api/sync.dart' as rust_sync;
import 'zeconnect_format.dart' show txidForDisplay;

abstract interface class ZeconnectLedger {
  /// Every transaction of [account], keyed by txid in explorer byte order.
  /// Throws when the history cannot be read.
  Future<Map<String, HistoryTx>> history(String account);

  /// Whether [account] is scanned to the chain tip.
  bool fullyScanned(String account);

  /// The height up to which the wallet is scanned with no block left out.
  Future<int> scannedTo();

  /// The height after which nothing Vizor signs for a send proposed by now
  /// can be mined. Throws when it is not known.
  Future<int> latestExpiry();

  /// The mined transactions of [account] above height [above] that pay every
  /// one of [outputs], (address, zatoshi), each by an output of its own.
  /// Throws when the outputs of one that [account] sent are not all known.
  Future<List<MinedPayment>> paying(
    String account,
    List<(String, int)> outputs, {
    required int above,
  });
}

/// The ledger over Vizor's wallet database.
class VizorLedger implements ZeconnectLedger {
  VizorLedger(this._ref);
  final Ref _ref;

  String get _network => _ref.read(rpcEndpointProvider).networkName;

  @override
  Future<Map<String, HistoryTx>> history(String account) async {
    final history = await rust_sync.getTransactionHistory(
      dbPath: await getWalletDbPath(),
      network: _network,
      accountUuid: account,
    );
    return {
      for (final tx in history)
        // The history keeps ids in digest order; the app's are in explorer
        // order (§6.3).
        txidForDisplay(tx.txidHex): HistoryTx(
          minedHeight: tx.minedHeight.toInt(),
          expired: tx.expiredUnmined,
          balanceDelta: tx.accountBalanceDelta,
        ),
    };
  }

  @override
  bool fullyScanned(String account) {
    final s = _ref.read(syncProvider).value;
    return s != null &&
        s.isSyncComplete &&
        !s.isSyncing &&
        s.accountUuid == account &&
        s.scannedHeight >= s.chainTipHeight;
  }

  @override
  Future<int> scannedTo() async => (await rust_sync.getSyncStatus(
    dbPath: await getWalletDbPath(),
    network: _network,
  )).scannedHeight.toInt();

  @override
  Future<int> latestExpiry() async => (await rust_sync.getLatestSendExpiry(
    dbPath: await getWalletDbPath(),
    network: _network,
  )).toInt();

  @override
  Future<List<MinedPayment>> paying(
    String account,
    List<(String, int)> outputs, {
    required int above,
  }) async => [
    for (final t in await rust_sync.getTransactionsPaying(
      dbPath: await getWalletDbPath(),
      network: _network,
      accountUuid: account,
      aboveHeight: BigInt.from(above),
      outputs: [
        for (final (address, zat) in outputs)
          rust_sync.PaidOutput(address: address, zatoshi: BigInt.from(zat)),
      ],
    ))
      (txid: txidForDisplay(t.txidHex), height: t.minedHeight.toInt()),
  ];
}
