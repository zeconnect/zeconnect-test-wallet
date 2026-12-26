// The memo of a connected app's request, from the request as the core holds it
// to the transaction (zeconnect CONNECT §6.2 rules 6 and 13): the review shows
// the whole of it, and the transaction is proposed and signed from the same
// ZIP 321 text. The Rust test `the_memo_of_an_apps_request_is_the_memo_its_payee_reads`
// (rust/src/wallet/sync_engine/swap_private/tests/app_requests.rs) builds the
// transaction of that text and has the payee decrypt it:
//
//   fvm flutter test test/features/zeconnect/zeconnect_memo_test.dart \
//     --dart-define=VIZOR_ZECONNECT=true --dart-define=ZC=<zeconnect checkout>
// ignore_for_file: depend_on_referenced_packages
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:zcash_wallet/src/app_bootstrap.dart';
import 'package:zcash_wallet/src/core/l10n/app_language.dart';
import 'package:zcash_wallet/src/core/storage/app_secure_store.dart';
import 'package:zcash_wallet/src/core/storage/linux_keyring_coordinator.dart';
import 'package:zcash_wallet/src/core/storage/linux_secret_operation_guard.dart';
import 'package:zcash_wallet/src/core/theme/app_theme.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_native.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_screen.dart';
import 'package:zcash_wallet/src/providers/account_provider.dart';
import 'package:zcash_wallet/src/providers/sync_provider.dart';
import 'package:zcash_wallet/src/rust/api/sync.dart' as rust_sync;
import 'package:zcash_wallet/src/rust/frb_generated.dart';
import 'package:zeconnect_wallet/testing.dart';
import 'package:zeconnect_wallet/zeconnect_wallet.dart' hide PreparedPayment;

import 'support/consent.dart';
import 'support/rig.dart';

const zc = String.fromEnvironment('ZC');
// The directory listens on port, its Oblivious HTTP relay on port + 1.
const port = 18785;

/// APP_MEMO and APP_URI of the Rust test.
const memo = 'Dinner, row 1\nrow 2 \u{e9} \u{1f35c}';
final uri = File(
  'rust/src/wallet/sync_engine/swap_private/tests/app_request_uri.txt',
).readAsStringSync().trim();
final payee = RegExp(r'address=(u1[a-z0-9]+)&').firstMatch(uri)!.group(1)!;

class _Accounts extends AccountNotifier {
  @override
  FutureOr<AccountState> build() => const AccountState(
    accounts: [AccountInfo(uuid: 'acct-1', name: 'Test', order: 0)],
    activeAccountUuid: 'acct-1',
  );
  @override
  Future<Uint8List?> getMnemonicBytesForAccount(String uuid) async => Uint8List.fromList([1, 2, 3]);
}

class _Sync extends SyncNotifier {
  @override
  Future<SyncState> build() async => SyncState(accountUuid: 'acct-1', hasAccountScopedData: true);
  @override
  Future<void> refreshAfterSend() async {}
  @override
  Future<T> runWithAuthoritativeSpendable<T>({
    required String accountUuid,
    required Future<T> Function() operation,
    bool quantumSafe = false,
    bool prepareHardwareKeys = false,
  }) => operation();
}

class _Paths extends Fake with MockPlatformInterfaceMixin implements PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
}

/// Vizor's Rust over [uri] alone. What it reads of it is what the Rust test
/// has the reader return.
class _Rust implements RustLibApi {
  final proposed = <String>[];
  final executed = <BigInt>[];

  @override
  Future<List<rust_sync.PaymentUriOutput>> crateApiSyncPaymentUriOutputs({required String paymentUri}) async {
    if (paymentUri != uri) throw StateError('another request: $paymentUri');
    return [
      rust_sync.PaymentUriOutput(address: payee, zatoshi: BigInt.from(100000), memo: memo),
      rust_sync.PaymentUriOutput(address: payee, zatoshi: BigInt.from(200000)),
    ];
  }

  @override
  Future<rust_sync.ProposalResult> crateApiSyncProposeSendMulti({
    required String dbPath,
    required String network,
    required String accountUuid,
    required String sendFlowId,
    required String paymentUri,
  }) async {
    proposed.add(paymentUri);
    return rust_sync.ProposalResult(
      proposalId: BigInt.from(7),
      needsSaplingParams: false,
      feeZatoshi: BigInt.from(15000),
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName != #crateApiSyncExecuteProposal) return super.noSuchMethod(invocation);
    executed.add(invocation.namedArguments[#proposalId] as BigInt);
    return Future.value(rust_sync.ExecuteProposalResult(
      notices: const [],
      txids: 'ab' * 32,
      status: 'broadcasted',
      broadcastedCount: 1,
      totalCount: 1,
    ));
  }
}

void main() {
  if (zc.isEmpty) {
    test('over the core and a mailbox', () {}, skip: 'needs --dart-define=ZC=<zeconnect checkout>');
    return;
  }
  TestWidgetsFlutterBinding.ensureInitialized();
  final rust = _Rust();
  TestMailbox? server;
  setUpAll(() async {
    RustLib.initMock(api: rust);
    loadZeconnectLibrary(hostLibraryPath: '$zc/ffi/target/debug/libzeconnect_ffi.dylib');
    markZeconnectLoadedForTest();
    HttpOverrides.global = null;
    server = await startTestMailbox('$zc/mailbox/target/debug/zeconnect-mailbox', port);
  });
  tearDownAll(() {
    server?.kill();
    RustLib.dispose();
  });

  testWidgets('the memo of a request is shown whole and is in the text that is signed', (t) async {
    t.view.physicalSize = const Size(1200, 4000);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    HttpOverrides.global = null; // testWidgets answers every request 400
    FlutterSecureStorage.setMockInitialValues({kWalletDbNameKey: 'zcash_wallet_memo.db'});
    final directory = Directory.systemTemp.createTempSync('memo-');
    final oldPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(directory.path);
    addTearDown(() {
      PathProviderPlatform.instance = oldPaths;
      directory.deleteSync(recursive: true);
    });
    final store = AppSecureStore.testing(storage: const FlutterSecureStorage(), enforceSessionGeneration: true)
      ..setSessionPassword('Testpass1!');
    final coordinator = LinuxKeyringCoordinator.testing();
    addTearDown(coordinator.dispose);

    final encoded = base64Url.encode(utf8.encode(memo)).replaceAll('=', '');
    expect('&memo=$encoded&'.allMatches(uri), hasLength(1));
    final rig = (await t.runAsync(() async {
      final rig = await Rig.paired(server!.route, networkName: 'main', overrides: [
        appBootstrapProvider.overrideWithValue(AppBootstrapState.empty),
        linuxSecretOperationStoreProvider.overrideWithValue(store),
        linuxKeyringCoordinatorProvider.overrideWithValue(coordinator),
        accountProvider.overrideWith(_Accounts.new),
        syncProvider.overrideWith(_Sync.new),
      ]);
      final id = hexOf(await rig.app.request([
        for (final zat in [100000, 200000]) PaymentSpec(address: payee, amountZat: zat, label: null),
      ]));
      await rig.pollUntil(() => rig.hub.holds(id));
      // An app that uses this core names no memo, so the request is given one
      // where the connector keeps it. The text is otherwise the core's own.
      expect(rig.hub.requests.single.uri, uri.replaceFirst('&memo=$encoded', ''));
      await rig.restart(edit: (saved) {
        final r = (saved['requests'] as List).single as Map;
        r['uri'] = uri;
        ((r['payments'] as List).first as Map)['memo'] = memo;
      });
      await rig.container.read(accountProvider.future);
      await rig.container.read(syncProvider.future);
      return rig;
    }))!;

    await t.pumpWidget(UncontrolledProviderScope(
      container: rig.container,
      child: MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        builder: (context, child) => AppTheme(data: AppThemeData.light, child: child!),
        home: ZeconnectReviewScreen(request: rig.hub.requests.single, deps: ZeconnectPayDeps.vizor),
      ),
    ));
    Future<void> until(String key) async {
      final f = find.byKey(Key(key));
      for (var i = 0; i < 100 && f.evaluate().isEmpty; i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await t.pump(const Duration(milliseconds: 20));
      }
      expect(f, findsOneWidget);
    }

    await until('zeconnect_approve');
    expect(t.widget<SelectableText>(find.byKey(const Key('zeconnect_memo_0'))).data, memo);
    expect(find.byKey(const Key('zeconnect_memo_1')), findsNothing);
    await tapConsent(t, 'zeconnect_approve');
    await until('zeconnect_answer');
    expect(rust.proposed, [uri]);
    expect(rust.executed, [BigInt.from(7)]);
    await t.pumpWidget(const SizedBox());
    rig.container.dispose();
    await t.pump(const Duration(seconds: 16)); // an in-flight GET's timeout
  }, timeout: const Timeout(Duration(minutes: 2)));
}
