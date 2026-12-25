// A request that ends while it is undecided, by its end time, by the app
// taking it back or with the session (zeconnect CONNECT §5.4, §6.7): an open
// review of a payment or a swap leaves the screen, says which, and cannot be
// approved, an approval under way signs nothing once the session is over, a
// payment already signed is finished and shown, and an erase of the wallet
// answers what is undecided before it revokes. Over the real core and a real
// mailbox, with the package's TestApp as the app:
//
//   fvm flutter test test/features/zeconnect/zeconnect_session_end_test.dart \
//     --dart-define=VIZOR_ZECONNECT=true --dart-define=ZC=<zeconnect checkout>
// ignore_for_file: depend_on_referenced_packages
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:zcash_wallet/src/app_bootstrap.dart';
import 'package:zcash_wallet/src/core/l10n/app_language.dart';
import 'package:zcash_wallet/src/core/storage/app_secure_store.dart';
import 'package:zcash_wallet/src/core/storage/linux_keyring_coordinator.dart';
import 'package:zcash_wallet/src/core/storage/linux_secret_operation_guard.dart';
import 'package:zcash_wallet/src/core/theme/app_theme.dart';
import 'package:zcash_wallet/src/features/swap/models/swap_deposit_broadcast_result.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_hub.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_logic.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_native.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_pay.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_screen.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_store.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_swap.dart';
import 'package:zcash_wallet/src/providers/account_provider.dart';
import 'package:zcash_wallet/src/providers/rpc_endpoint_provider.dart';
import 'package:zcash_wallet/src/providers/sync_provider.dart';
import 'package:zcash_wallet/src/rust/api/sync.dart' as rust_sync;
import 'package:zcash_wallet/src/rust/frb_generated.dart';
import 'package:zeconnect_wallet/testing.dart';
import 'package:zeconnect_wallet/zeconnect_wallet.dart'
    hide PreparedPayment;

import '../../support/direct_mailbox_client.dart';
import '../../support/test_l10n.dart';
import 'support/signing.dart';
import 'support/swap_fakes.dart';

const zc = String.fromEnvironment('ZC');
// The directory listens on port, its Oblivious HTTP relay on port + 1.
const port = 18771;
const account = 'acct-1';

// Mainnet address (zeconnect ffi `fixture_addresses`, mainOrchardUa2).
const payee =
    'u1xsr8tnx5d2ayfzgp09e0x9tt3cyepx3yzsx4nrvv0wezkj4puc9g88pfhq2tswlu779spkwke8vzja6ymgafpqe20uwd7fn8dyvq2hpp';

int now() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

/// Stored secrets whose writes under [holdKey] wait for [release], and which
/// while [locked] refuse every read and write, as a locked wallet's do.
class _Secrets extends TestSecrets {
  bool locked = false;
  String? holdKey;
  final held = Completer<void>();
  final release = Completer<void>();

  @override
  Future<String?> read(String key) async {
    if (locked) throw StateError('locked');
    return super.read(key);
  }

  @override
  Future<void> write(String key, String value) async {
    if (locked) throw StateError('locked');
    if (key == holdKey) {
      if (!held.isCompleted) held.complete();
      await release.future;
    }
    await super.write(key, value);
  }
}

/// The hub's client over a network that can be [offline]: requests then
/// never end.
class _Network {
  bool offline = false;
  http.Client client() => _NetworkClient(this, directMailboxClient());
}

class _NetworkClient extends http.BaseClient {
  _NetworkClient(this._network, this._inner);
  final _Network _network;
  final http.Client _inner;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _network.offline ? Completer<http.StreamedResponse>().future : _inner.send(request);

  @override
  void close() => _inner.close();
}

class _Rig {
  _Rig(this.container, this.hub, this.app, this.secrets, this.network);
  final ProviderContainer container;
  final ZeconnectHub hub;
  final TestApp app;
  final _Secrets secrets;
  final _Network network;

  Future<void> pollUntil(bool Function() done) async {
    for (var i = 0; i < 1500 && !done(); i++) {
      await hub.connector!.poll();
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(done(), isTrue);
  }

  Future<IncomingRequest> payment({int zat = 100000}) async {
    final id = hexOf(await app.request([PaymentSpec(address: payee, amountZat: zat, label: 'Asha')]));
    await pollUntil(() => hub.holds(id));
    return hub.connector!.requests.firstWhere((r) => r.requestIdHex == id);
  }

  Future<IncomingSwapRequest> swap() async {
    final id = hexOf(await app.requestSwap(usdcBase));
    await pollUntil(() => hub.holds(id));
    return hub.connector!.swapRequests.firstWhere((r) => r.requestIdHex == id);
  }

  /// The app ends the session, and the wallet has heard it.
  Future<void> appEnds() async {
    await app.revoke();
    await pollUntil(() => !hub.paired);
  }
}

class _Accounts extends AccountNotifier {
  /// Completes once the spending key is asked for; it is given on [release].
  Completer<void> asked = Completer<void>();
  Completer<void> release = Completer<void>();

  @override
  FutureOr<AccountState> build() => const AccountState(
    accounts: [AccountInfo(uuid: account, name: 'Test', order: 0)],
    activeAccountUuid: account,
  );

  @override
  Future<Uint8List?> getMnemonicBytesForAccount(String uuid) async {
    asked.complete();
    await release.future;
    return Uint8List.fromList([1, 2, 3]);
  }
}

class _Sync extends SyncNotifier {
  @override
  Future<SyncState> build() async => SyncState(accountUuid: account, hasAccountScopedData: true);
  @override
  Future<void> refreshAfterSend() async {}
}

class _Paths extends Fake with MockPlatformInterfaceMixin implements PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
}

const _txid = '64f0bd7fe30ce23753358fe3a2dc835b8fba9c0274c4e2c54a6f73114cb55639';

class _Rust implements RustLibApi {
  int executed = 0;
  int discarded = 0;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    switch (invocation.memberName) {
      case #crateApiSyncExecuteProposal:
        executed++;
        return Future.value(const rust_sync.ExecuteProposalResult(
          notices: [],
          txids: _txid,
          status: 'broadcasted',
          broadcastedCount: 1,
          totalCount: 1,
        ));
      case #crateApiSyncDiscardProposal:
        discarded++;
        return Future<void>.value();
      default:
        return super.noSuchMethod(invocation);
    }
  }
}

PreparedPayment _prepared(IncomingRequest r) => PreparedPayment(
  request: r,
  accountUuid: account,
  sendFlowId: 'zeconnect-test',
  payments: [
    for (final p in r.payments) ReviewPayment(address: p.address, amountZat: p.amountZat, label: p.label),
  ],
  proposal: rust_sync.ProposalResult(
    proposalId: BigInt.from(7),
    needsSaplingParams: false,
    feeZatoshi: BigInt.from(15000),
  ),
);

/// What the payment screen asked of its seam.
class _Calls {
  final released = <PreparedPayment>[];
  int paid = 0;
}

ZeconnectPayDeps _seam(
  _Calls calls, {
  Future<void> Function()? preparing,
  Future<PayEnd> Function(ZeconnectHub hub, PreparedPayment p)? pay,
}) => ZeconnectPayDeps(
  prepare: (ref, hub, r) async {
    await preparing?.call();
    return (_prepared(r), null);
  },
  release: (ref, p) async => calls.released.add(p),
  pay: (ref, hub, p) {
    calls.paid++;
    return pay!(hub, p);
  },
);

/// Runs [f] in real time while the test's own zone is pumped: the connector
/// may wait for a turn that an approval tapped in that zone holds.
Future<void> pumped(WidgetTester t, Future<void> Function() f) async {
  var done = false;
  await t.runAsync(() async => unawaited(f().then((_) => done = true)));
  for (var i = 0; i < 500 && !done; i++) {
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await t.pump(const Duration(milliseconds: 20));
  }
  expect(done, isTrue);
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
  setUp(() {
    rust
      ..executed = 0
      ..discarded = 0;
  });

  (ProviderContainer, ZeconnectHub) open(_Secrets secrets, _Network network, {_Accounts? accounts}) {
    final store = AppSecureStore.testing(storage: const FlutterSecureStorage(), enforceSessionGeneration: true)
      ..setSessionPassword('Testpass1!');
    final coordinator = LinuxKeyringCoordinator.testing();
    addTearDown(coordinator.dispose);
    final c = ProviderContainer(overrides: [
      appBootstrapProvider.overrideWithValue(AppBootstrapState.empty),
      rpcEndpointProvider.overrideWith(MainRpc.new),
      linuxSecretOperationStoreProvider.overrideWithValue(store),
      linuxKeyringCoordinatorProvider.overrideWithValue(coordinator),
      accountProvider.overrideWith(() => accounts ?? _Accounts()),
      syncProvider.overrideWith(_Sync.new),
      zeconnectHubProvider.overrideWith((ref) {
        final hub = ZeconnectHub(ref, secrets: secrets, httpClient: network.client, ledger: FakeLedger());
        ref.onDispose(hub.dispose);
        return hub;
      }),
    ]);
    addTearDown(c.dispose);
    return (c, c.read(zeconnectHubProvider));
  }

  Future<_Rig> paired({_Accounts? accounts}) async {
    HttpOverrides.global = null; // testWidgets answers every request 400
    final secrets = _Secrets();
    final network = _Network();
    final (c, hub) = open(secrets, network, accounts: accounts);
    final app = TestApp(server!.route, now, hello: const AppHello(appName: 'Splitz', maxZat: 2100000000000000, returnLink: null));
    expect(await hub.pair(await app.offer()), isA<Done<String>>());
    for (var i = 0; i < 100 && !await app.acceptMsg1(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    final rig = _Rig(c, hub, app, secrets, network);
    await rig.pollUntil(() => hub.connector!.phase == WalletPhase.confirming);
    expect(await hub.confirm(account), isA<Done<void>>());
    addTearDown(app.mailbox.close);
    return rig;
  }

  Future<void> show(WidgetTester t, _Rig rig, Widget screen) async {
    t.view.physicalSize = const Size(1200, 4000);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(UncontrolledProviderScope(
      container: rig.container,
      child: MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        builder: (context, child) => AppTheme(data: AppThemeData.light, child: child!),
        home: screen,
      ),
    ));
  }

  Future<void> until(WidgetTester t, Finder f) async {
    for (var i = 0; i < 100 && f.evaluate().isEmpty; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump(const Duration(milliseconds: 20));
    }
    expect(f, findsOneWidget);
  }

  /// Leaves the screen and lets an in-flight GET time out.
  Future<void> leave(WidgetTester t, _Rig rig) async {
    await t.pumpWidget(const SizedBox());
    rig.container.dispose();
    await t.pump(const Duration(seconds: 16));
  }

  String textOf(WidgetTester t, String key) => (t.widget(find.byKey(Key(key))) as Text).data!;

  const ended = Key('zeconnect_session_ended');
  const limit = Timeout(Duration(minutes: 2));

  group('an open review', () {
    for (final byApp in [true, false]) {
      testWidgets('of a payment ends when the ${byApp ? 'app' : 'wallet'} ends the session', (t) async {
        final rig = (await t.runAsync(paired))!;
        final r = (await t.runAsync(rig.payment))!;
        final calls = _Calls();
        await show(t, rig, ZeconnectReviewScreen(request: r, deps: _seam(calls)));
        await until(t, find.byKey(const Key('zeconnect_approve')));
        await t.runAsync(byApp ? rig.appEnds : rig.hub.disconnect);
        await until(t, find.byKey(ended));
        expect(textOf(t, 'zeconnect_session_ended'),
            byApp ? testL10n.zeconnectEndedByApp : testL10n.zeconnectEndedByWallet);
        expect(find.byKey(const Key('zeconnect_approve')), findsNothing);
        expect(find.byKey(const Key('zeconnect_decline')), findsNothing);
        expect(find.byKey(const Key('zeconnect_done')), findsOneWidget);
        expect((calls.paid, calls.released.length), (0, 1));
        await leave(t, rig);
        expect(calls.released, hasLength(1), reason: 'released once');
      }, timeout: limit);

      testWidgets('of a swap ends when the ${byApp ? 'app' : 'wallet'} ends the session', (t) async {
        final rig = (await t.runAsync(paired))!;
        final r = (await t.runAsync(rig.swap))!;
        final sender = Sender();
        await show(t, rig, ZeconnectSwapReviewScreen(request: r, deps: deps(OneClick(), sender)));
        await until(t, find.byKey(const Key('zeconnect_swap_approve')));
        expect(textOf(t, 'zeconnect_app_name_claim'), testL10n.zeconnectAppNameClaim('Splitz'));
        await t.runAsync(byApp ? rig.appEnds : rig.hub.disconnect);
        await until(t, find.byKey(ended));
        expect(textOf(t, 'zeconnect_session_ended'),
            byApp ? testL10n.zeconnectEndedByApp : testL10n.zeconnectEndedByWallet);
        expect(find.byKey(const Key('zeconnect_swap_approve')), findsNothing);
        expect(sender.sent, isEmpty);
        await leave(t, rig);
      }, timeout: limit);
    }

    for (final swap in [false, true]) {
      for (final expires in [true, false]) {
        testWidgets('of a ${swap ? 'swap' : 'payment'} ends when the request ${expires ? 'expires' : 'is withdrawn'}',
            (t) async {
          final rig = (await t.runAsync(paired))!;
          final (r, other) = (await t.runAsync(() async {
            final at = rig.app.expiresIn(expires ? 6 : 600);
            final id = hexOf(swap
                ? await rig.app.requestSwap(usdcBase.copyWith(expires: at))
                : await rig.app.request([PaymentSpec(address: payee, amountZat: 100000, label: 'Asha')], expires: at));
            await rig.pollUntil(() => rig.hub.holds(id));
            final c = rig.hub.connector!;
            return (
              <PendingRequest>[...c.requests, ...c.swapRequests].single,
              await rig.payment(zat: 5),
            );
          }))!;
          final calls = _Calls();
          final sender = Sender();
          final approve = Key(swap ? 'zeconnect_swap_approve' : 'zeconnect_approve');
          await show(t, rig, switch (r) {
            final IncomingRequest r => ZeconnectReviewScreen(request: r, deps: _seam(calls)),
            final IncomingSwapRequest r => ZeconnectSwapReviewScreen(request: r, deps: deps(OneClick(), sender)),
          });
          await until(t, find.byKey(approve));
          // The other request's end is not this one's.
          await t.runAsync(() async {
            await rig.app.withdraw(other.requestId);
            await rig.pollUntil(() => !rig.hub.holds(other.requestIdHex));
          });
          await t.pump();
          expect(find.byKey(approve), findsOneWidget);
          await t.runAsync(() async {
            if (!expires) await rig.app.withdraw(r.requestId);
            await rig.pollUntil(() => !rig.hub.holds(r.requestIdHex));
          });
          final gone = expires ? 'zeconnect_request_expired' : 'zeconnect_request_withdrawn';
          await until(t, find.byKey(Key(gone)));
          expect(textOf(t, gone), expires ? testL10n.zeconnectRequestExpired : testL10n.zeconnectRequestWithdrawn('Splitz'));
          expect(textOf(t, 'zeconnect_status_title'),
              expires ? testL10n.zeconnectRequestExpiredTitle : testL10n.zeconnectRequestWithdrawnTitle);
          expect(find.byKey(approve), findsNothing);
          expect(find.byKey(Key(swap ? 'zeconnect_swap_decline' : 'zeconnect_decline')), findsNothing);
          expect((calls.paid, calls.released.length), (0, swap ? 0 : 1));
          expect(sender.sent, isEmpty);
          await leave(t, rig);
        }, timeout: limit);
      }

      testWidgets('of a ${swap ? 'swap' : 'payment'} being signed elsewhere offers no approval', (t) async {
        final rig = (await t.runAsync(paired))!;
        final r = (await t.runAsync<PendingRequest>(() => swap ? rig.swap() : rig.payment()))!;
        const deposit = SwapDeposit(provider: 'near-intents', depositAddress: depositAddress);
        await t.runAsync(() => leaveSigning(rig.hub, r, deposit: swap ? deposit : null));
        final calls = _Calls();
        await show(t, rig, switch (r) {
          final IncomingRequest r => ZeconnectReviewScreen(request: r, deps: _seam(calls)),
          final IncomingSwapRequest r => ZeconnectSwapReviewScreen(request: r, deps: deps(OneClick(), Sender())),
        });
        await until(t, find.byKey(const Key('zeconnect_request_begun')));
        expect(textOf(t, 'zeconnect_request_begun'), testL10n.zeconnectRequestMayBePaid);
        expect(find.byKey(Key(swap ? 'zeconnect_swap_approve' : 'zeconnect_approve')), findsNothing);
        expect(calls.paid, 0);
        await leave(t, rig);
      }, timeout: limit);
    }

    testWidgets('releases a proposal that is made after the session ended', (t) async {
      final rig = (await t.runAsync(paired))!;
      final r = (await t.runAsync(rig.payment))!;
      final calls = _Calls();
      final gate = Completer<void>();
      await show(t, rig, ZeconnectReviewScreen(request: r, deps: _seam(calls, preparing: () => gate.future)));
      await t.runAsync(rig.appEnds);
      await until(t, find.byKey(ended));
      expect(calls.released, isEmpty);
      gate.complete();
      await t.pump();
      await t.pump();
      expect(calls.released, hasLength(1));
      expect(find.byKey(const Key('zeconnect_approve')), findsNothing);
      await leave(t, rig);
    }, timeout: limit);

    testWidgets('stays open while another request of the session is answered', (t) async {
      final rig = (await t.runAsync(paired))!;
      final (r, other) = (await t.runAsync(() async => (await rig.payment(), await rig.payment(zat: 5))))!;
      final calls = _Calls();
      final txid = txidBytes(_txid)!;
      await show(t, rig, ZeconnectReviewScreen(
        request: r,
        deps: _seam(calls, pay: (hub, p) async {
          final sent = await hub.answer(p.request.requestId, Broadcast(txid));
          return PayEnd(Broadcast(txid), told: hub.reaches(sent));
        }),
      ));
      await until(t, find.byKey(const Key('zeconnect_approve')));
      await t.runAsync(() => rig.hub.answer(other.requestId, const Declined()));
      await t.pump();
      expect(find.byKey(ended), findsNothing);
      await t.tap(find.byKey(const Key('zeconnect_approve')));
      await until(t, find.byKey(const Key('zeconnect_answer')));
      expect(textOf(t, 'zeconnect_answer'), 'Sent. Transaction $_txid');
      expect(calls.paid, 1);
      await leave(t, rig);
    }, timeout: limit);
  });

  group('an approval under way', () {
    testWidgets('of a payment signs nothing when the session ends before its record is written', (t) async {
      final rig = (await t.runAsync(paired))!;
      final r = (await t.runAsync(rig.payment))!;
      final review = _seam(_Calls());
      await show(t, rig, ZeconnectReviewScreen(
        request: r,
        deps: ZeconnectPayDeps(prepare: review.prepare, release: releasePayment, pay: ZeconnectPayDeps.vizor.pay),
      ));
      await until(t, find.byKey(const Key('zeconnect_approve')));
      rig.secrets.holdKey = kZeconnectRecordsKey;
      await t.tap(find.byKey(const Key('zeconnect_approve')));
      for (var i = 0; i < 100 && !rig.secrets.held.isCompleted; i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await t.pump(const Duration(milliseconds: 20));
      }
      expect(rig.secrets.held.isCompleted, isTrue);
      await t.runAsync(() async {
        await rig.appEnds();
        rig.secrets.release.complete();
      });
      await until(t, find.byKey(ended));
      expect((rust.executed, rust.discarded), (0, 1));
      await leave(t, rig);
    }, timeout: limit);

    for (final ends in [true, false]) {
      testWidgets('of a payment waiting for the spending key: ${ends ? 'the session ends' : 'it goes on'}', (t) async {
        FlutterSecureStorage.setMockInitialValues({kWalletDbNameKey: 'zcash_wallet_session_end.db'});
        final directory = Directory.systemTemp.createTempSync('session-end-');
        final oldPaths = PathProviderPlatform.instance;
        PathProviderPlatform.instance = _Paths(directory.path);
        addTearDown(() {
          PathProviderPlatform.instance = oldPaths;
          directory.deleteSync(recursive: true);
        });
        final accounts = _Accounts();
        final rig = (await t.runAsync(() => paired(accounts: accounts)))!;
        final r = (await t.runAsync(() async {
          await rig.container.read(accountProvider.future);
          await rig.container.read(syncProvider.future);
          return rig.payment();
        }))!;
        final review = _seam(_Calls());
        await show(t, rig, ZeconnectReviewScreen(
          request: r,
          deps: ZeconnectPayDeps(prepare: review.prepare, release: releasePayment, pay: ZeconnectPayDeps.vizor.pay),
        ));
        await until(t, find.byKey(const Key('zeconnect_approve')));
        await t.tap(find.byKey(const Key('zeconnect_approve')));
        for (var i = 0; i < 100 && !accounts.asked.isCompleted; i++) {
          await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
          await t.pump(const Duration(milliseconds: 20));
        }
        expect(accounts.asked.isCompleted, isTrue);
        expect(rust.executed, 0);
        if (ends) await pumped(t, rig.appEnds);
        accounts.release.complete();
        await until(t, find.byKey(ends ? ended : const Key('zeconnect_answer')));
        expect((rust.executed, rust.discarded), ends ? (0, 1) : (1, 0));
        if (!ends) {
          expect(textOf(t, 'zeconnect_answer'), 'Sent. Transaction $_txid');
          final ev = await t.runAsync(() => rig.app.nextEvent(tries: 200));
          expect((ev! as EventPaymentResult).result.status, ResultStatus.broadcast);
        }
        await leave(t, rig);
      }, timeout: limit);
    }

    for (final (name, record) in [('its record is written', true), ('the deposit is proposed', false)]) {
      test('of a swap signs nothing when the session ends before $name', () async {
        final rig = await paired();
        final r = await rig.swap();
        final sender = Sender(proposing: record ? null : rig.appEnds);
        final d = deps(OneClick(), sender);
        final (p, _) = await prepareSwap(deps: d, accountUuid: account, request: r);
        if (record) rig.secrets.holdKey = kZeconnectRecordsKey;
        final paying = paySwapAndAnswer(deps: d, hub: rig.hub, p: p!);
        if (record) {
          await rig.secrets.held.future;
          await rig.appEnds();
          rig.secrets.release.complete();
        }
        final end = await paying;
        expect((end.answer, end.told), (null, false));
        expect(sender.sent, isEmpty);
      }, timeout: limit);
    }

    test('may not begin signing once the session ended while its record was written', () async {
      for (final ends in [false, true]) {
        final rig = await paired();
        final r = await rig.payment();
        rig.secrets.holdKey = kZeconnectRecordsKey;
        var signed = 0;
        Future<PayEnd> pay() => payWith(rig.hub, r, (_) async {
          signed++;
          return Broadcast(txidBytes(_txid)!);
        });
        final paying = pay();
        await rig.secrets.held.future;
        if (ends) await rig.appEnds();
        rig.secrets.release.complete();
        expect((await paying).bar, ends ? SigningBar.ended : null);
        expect(signed, ends ? 0 : 1);
        // Nor by asking again; and a request is signed once.
        await pay();
        expect(signed, ends ? 0 : 1);
      }
    }, timeout: limit);

    test('of a swap whose quote expires while the deposit is proposed is not built', () async {
      final rig = await paired();
      final r = await rig.swap();
      final until = DateTime.now().toUtc().add(const Duration(seconds: 8));
      final sender = Sender(
        proposing: () => Future<void>.delayed(until.difference(DateTime.now().toUtc())),
      );
      final d = deps(OneClick(deadline: '${until.toIso8601String().split('.').first}Z'), sender);
      final (p, why) = await prepareSwap(deps: d, accountUuid: account, request: r);
      expect(why, isNull);
      final end = await paySwapAndAnswer(deps: d, hub: rig.hub, p: p!);
      expect(end.answer, isA<NotBuilt>());
      expect(end.told, isTrue);
      expect(sender.sent, isEmpty);
      final res = (await rig.app.nextEvent(tries: 200))! as EventSwapPaymentResult;
      expect((res.result.status, res.result.reason),
          (ResultStatus.notBuilt, 'The quote expired before approval; ask again.'));
    }, timeout: limit);
  });

  group('once signing has begun', () {
    testWidgets('a payment is finished, and says the app could not be told', (t) async {
      final rig = (await t.runAsync(paired))!;
      final r = (await t.runAsync(rig.payment))!;
      final began = Completer<void>(), signed = Completer<void>();
      await show(t, rig, ZeconnectReviewScreen(
        request: r,
        deps: _seam(_Calls(), pay: (hub, p) async {
          return payWith(hub, p.request, (_) async {
            began.complete();
            await signed.future;
            return Broadcast(txidBytes(_txid)!);
          });
        }),
      ));
      await until(t, find.byKey(const Key('zeconnect_approve')));
      await t.tap(find.byKey(const Key('zeconnect_approve')));
      await pumped(t, () => began.future);
      await pumped(t, rig.appEnds);
      await t.pump();
      expect(find.byKey(ended), findsNothing, reason: 'still sending');
      signed.complete();
      await until(t, find.byKey(const Key('zeconnect_answer')));
      expect(textOf(t, 'zeconnect_answer'), 'Sent. Transaction $_txid\n${testL10n.zeconnectAppNotTold}');
      await leave(t, rig);
    }, timeout: limit);

    testWidgets('a swap is finished, and says the app could not be told', (t) async {
      final rig = (await t.runAsync(paired))!;
      final r = (await t.runAsync(rig.swap))!;
      final sender = Sender(
        result: const SwapDepositBroadcastResult(txHash: _txid, status: SwapDepositBroadcastStatus.broadcasted),
        signing: rig.appEnds,
      );
      await show(t, rig, ZeconnectSwapReviewScreen(request: r, deps: deps(OneClick(), sender)));
      await until(t, find.byKey(const Key('zeconnect_swap_approve')));
      await t.tap(find.byKey(const Key('zeconnect_swap_approve')));
      await until(t, find.byKey(const Key('zeconnect_swap_answer')));
      expect(textOf(t, 'zeconnect_swap_answer'), endsWith('\n${testL10n.zeconnectAppNotTold}'));
      expect(textOf(t, 'zeconnect_swap_answer'), contains(_txid));
      expect(sender.sent, hasLength(1));
      await leave(t, rig);
    }, timeout: limit);
  });

  group('erasing the wallet', () {
    test('answers every undecided request before the Revoke, and leaves nothing here', () async {
      final rig = await paired();
      final undecided = await rig.payment();
      final signing = await rig.payment(zat: 7);
      final swap = await rig.swap();
      final paidSwap = await rig.swap();
      await leaveSigning(rig.hub, signing);
      const deposit = SwapDeposit(provider: 'near-intents', depositAddress: depositAddress, reference: 'corr-1');
      await leaveSigning(rig.hub, paidSwap, deposit: deposit);

      await rig.hub.endForErase();
      expect(rig.hub.connector, isNull);
      expect(rig.secrets.m, isEmpty);
      final got = <String, (ResultStatus, String)>{};
      var revoked = false;
      for (var i = 0; i < 5; i++) {
        switch (await rig.app.nextEvent(tries: 200)) {
          case EventPaymentResult(:final result):
            got[hexOf(result.requestId)] = (result.status, result.reason);
          case EventSwapPaymentResult(:final result):
            got[hexOf(result.requestId)] = (result.status, result.reason);
            if (result.status == ResultStatus.builtUnsent) expect(result.depositAddress, depositAddress);
          case EventRevoked():
            revoked = true;
          case final other:
            fail('unexpected $other');
        }
        expect(revoked, i == 4, reason: 'the Revoke comes last');
      }
      expect(got[undecided.requestIdHex], (ResultStatus.notBuilt, disconnectedReason));
      expect(got[swap.requestIdHex], (ResultStatus.notBuilt, disconnectedReason));
      expect(got[signing.requestIdHex]!.$1, ResultStatus.builtUnsent);
      expect(got[paidSwap.requestIdHex]!.$1, ResultStatus.builtUnsent);
    }, timeout: limit);

    test('answers a request it had not read yet', () async {
      final rig = await paired();
      final id = await rig.app.request([PaymentSpec(address: payee, amountZat: 9, label: null)]);
      expect(rig.hub.connector!.requests, isEmpty);
      await rig.hub.endForErase();
      final res = (await rig.app.nextEvent(tries: 200))! as EventPaymentResult;
      expect((hexOf(res.result.requestId), res.result.status), (hexOf(id), ResultStatus.notBuilt));
      expect(await rig.app.nextEvent(tries: 200), isA<EventRevoked>());
    }, timeout: limit);

    test('opens a saved connection first', () async {
      final rig = await paired();
      final r = await rig.payment();
      rig.container.dispose();
      final (_, hub) = open(rig.secrets, rig.network);
      await hub.endForErase();
      final res = (await rig.app.nextEvent(tries: 200))! as EventPaymentResult;
      expect((hexOf(res.result.requestId), res.result.status), (r.requestIdHex, ResultStatus.notBuilt));
      expect(await rig.app.nextEvent(tries: 200), isA<EventRevoked>());
      expect(rig.secrets.m, isEmpty);
    }, timeout: limit);

    test('works while the wallet is locked: its secrets take no read or write', () async {
      final rig = await paired();
      final r = await rig.payment();
      rig.hub.pause();
      rig.secrets.locked = true;
      await rig.hub.endForErase();
      final res = (await rig.app.nextEvent(tries: 200))! as EventPaymentResult;
      expect((hexOf(res.result.requestId), res.result.status), (r.requestIdHex, ResultStatus.notBuilt));
      expect(await rig.app.nextEvent(tries: 200), isA<EventRevoked>());
    }, timeout: limit);

    test('removing another account leaves the connection as it is', () async {
      final rig = await paired();
      final r = await rig.payment();
      await rig.hub.endForErase(forAccount: 'acct-2');
      expect(rig.hub.holds(r.requestIdHex), isTrue);
      expect(rig.secrets.m, contains(kZeconnectConnectorKey));
      await rig.hub.endForErase(forAccount: account);
      expect((await rig.app.nextEvent(tries: 200)), isA<EventPaymentResult>());
      expect(await rig.app.nextEvent(tries: 200), isA<EventRevoked>());
    }, timeout: limit);

    test('without a network it ends within its wait, and leaves nothing here', () async {
      final rig = await paired();
      await rig.payment();
      rig.network.offline = true;
      final watch = Stopwatch()..start();
      await rig.hub.endForErase(wait: const Duration(seconds: 1));
      expect(watch.elapsed, lessThan(const Duration(seconds: 4)));
      expect(rig.hub.connector, isNull);
      expect(rig.secrets.m, isEmpty);
      // What the app then sees: no result and no Revoke.
      expect(await rig.app.nextEvent(tries: 20), isNull);
    }, timeout: limit);
  });
}
