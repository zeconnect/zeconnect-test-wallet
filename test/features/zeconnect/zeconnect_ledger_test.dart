// What a connected app's request is held against comes from Vizor's own wallet
// database, through the Rust bridge.
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_ledger.dart';
import 'package:zcash_wallet/src/core/storage/app_secure_store.dart';
import 'package:zcash_wallet/src/providers/rpc_endpoint_provider.dart';
import 'package:zcash_wallet/src/rust/api/sync.dart' as rust_sync;
import 'package:zcash_wallet/src/rust/frb_generated.dart';

import 'support/swap_fakes.dart';

/// [explorer] as the wallet database keeps it: digest order (CONNECT §6.3).
final digest = [for (var i = 62; i >= 0; i -= 2) explorer.substring(i, i + 2)].join();

class _Paths extends Fake with MockPlatformInterfaceMixin implements PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
}

class _Rust implements RustLibApi {
  final asked = <Map<Symbol, Object?>>[];

  @override
  dynamic noSuchMethod(Invocation invocation) {
    asked.add({for (final e in invocation.namedArguments.entries) e.key: e.value});
    switch (invocation.memberName) {
      case #crateApiSyncGetLatestSendExpiry:
        return Future.value(BigInt.from(1240));
      case #crateApiSyncGetSyncStatus:
        return Future.value(rust_sync.SyncProgress(
          scannedHeight: BigInt.from(1000),
          chainTipHeight: BigInt.from(1005),
          isSyncing: true,
          isComplete: false,
          syncJobId: '',
          syncJobFraction: 0,
          syncJobFromCompletedSync: false,
        ));
      case #crateApiSyncGetTransactionsPaying:
        return Future.value([rust_sync.PayingTransaction(txidHex: digest, minedHeight: BigInt.from(1100))]);
    }
    return super.noSuchMethod(invocation);
  }
}

void main() {
  final rust = _Rust();
  late Directory directory;
  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    RustLib.initMock(api: rust);
    directory = Directory.systemTemp.createTempSync('ledger-');
    PathProviderPlatform.instance = _Paths(directory.path);
    FlutterSecureStorage.setMockInitialValues({kWalletDbNameKey: 'w.db'});
  });
  tearDownAll(() {
    RustLib.dispose();
    directory.deleteSync(recursive: true);
  });

  test('heights and payments are the wallet database\'s, txids in explorer order', () async {
    final provider = Provider<ZeconnectLedger>(VizorLedger.new);
    final c = ProviderContainer(overrides: [rpcEndpointProvider.overrideWith(TestRpc.new)]);
    addTearDown(c.dispose);
    final ledger = c.read(provider);
    expect(await ledger.scannedTo(), 1000, reason: 'scanned without a gap, not the chain tip');
    expect(await ledger.latestExpiry(), 1240);
    rust.asked.clear();
    expect(await ledger.paying('acct-1', [('a', 5), ('b', 6)], above: 900), [(txid: explorer, height: 1100)]);
    final asked = rust.asked.single;
    expect((asked[#network], asked[#accountUuid], asked[#aboveHeight]), ('test', 'acct-1', BigInt.from(900)));
    expect((asked[#outputs]! as List<rust_sync.PaidOutput>).map((o) => (o.address, o.zatoshi)),
        [('a', BigInt.from(5)), ('b', BigInt.from(6))]);
  });
}
