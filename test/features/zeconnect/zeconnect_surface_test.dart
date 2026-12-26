// A paired app's request opens Vizor's review screen by itself, through the
// app-level incoming-link host: the stored pairing is opened once the
// wallet is unlocked, a new request is shown once, and never over unlock or
// a flow a gift card link would also wait for. The host groups run over the
// real core and a real mailbox, the app side played through the binding:
//
//   fvm flutter test test/features/zeconnect/zeconnect_surface_test.dart \
//     --dart-define=VIZOR_ZECONNECT=true --dart-define=ZC=<zeconnect checkout>
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:zcash_wallet/src/core/l10n/app_language.dart';
import 'package:zcash_wallet/app.dart';
import 'package:zcash_wallet/src/app_bootstrap.dart';
import 'package:zcash_wallet/src/core/config/rpc_endpoint_config.dart';
import 'package:zcash_wallet/src/core/navigation/vizor_deep_link.dart';
import 'package:zcash_wallet/src/core/theme/app_theme.dart';
import 'package:zcash_wallet/src/features/migration/providers/ironwood_migration_privacy_lock_provider.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_handoff.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_hub.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_logic.dart' show PayEnd, ReviewPayment;
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_native.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_pay.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_screen.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_store.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_surface.dart';
import 'package:zcash_wallet/src/providers/account_provider.dart';
import 'package:zcash_wallet/src/providers/app_security_provider.dart';
import 'package:zcash_wallet/src/providers/rpc_endpoint_provider.dart';
import 'package:zcash_wallet/src/providers/sync_provider.dart';
import 'package:zcash_wallet/src/providers/wallet_provider.dart';
import 'package:zcash_wallet/src/rust/api/sync.dart' as rust_sync;
import 'package:zcash_wallet/src/services/incoming_uri_service.dart';
import 'package:zeconnect_wallet/src/ffi/zeconnect_ffi.dart' as ffi;
import 'package:zeconnect_wallet/src/mailbox.dart' show Mailbox;
import 'package:zeconnect_wallet/testing.dart' show TestMailbox, startTestMailbox;
import 'package:zeconnect_wallet/zeconnect_wallet.dart'
    hide PreparedPayment, ZeconnectHandoff;

import '../../fakes/fake_sync_notifier.dart';

import '../../support/direct_mailbox_client.dart';
import 'support/consent.dart';

const zc = String.fromEnvironment('ZC');
const skipCore = !kZeconnectEnabled || zc == ''
    ? 'needs --dart-define=VIZOR_ZECONNECT=true --dart-define=ZC=<zeconnect checkout>'
    : null;

// The directory listens on port, its Oblivious HTTP relay on port + 1.
const port = 18769;

// Test-network addresses (zeconnect ffi `fixture_addresses`).
const orchardUa2 =
    'utest1dgxp9ecyjckf62qra442g6dhhsgn6eer85eje7d279zjnyawqmh8dp70lrx82advlw5es3d5c3meyh39rc50c55xyeh6clmugg5hgwga';
const orchardSaplingUa4 =
    'utest1ynl5yltk5cqjkpvxly9539zpe9ljv96zy8d9ghz7hyh6tjsqplrzssp8e0np9fpwfjkkfrz762rh3ym3plk54qw8nadt7axhq3ydqzkpepys6sfx4zhlacjay0aheg8y509ms9qfgukm53chhzely846cas4k2q2u4gguyvuluujr3g7';

int now() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

class _Rpc extends RpcEndpointNotifier {
  @override
  RpcEndpointConfig build() =>
      const RpcEndpointConfig(networkName: 'test', lightwalletdUrl: 'https://rpc.example:443');
}

/// Vizor's keychain as AppSecureStore behaves: a locked session throws on
/// read and write. Counts every read, and reads of the connector's blob.
class _Secrets implements SecretStrings {
  final m = <String, String>{};
  bool locked = false;
  int reads = 0;
  int lockedReads = 0;
  int connectorReads = 0;

  @override
  Future<String?> read(String key) async {
    reads++;
    if (key == kZeconnectConnectorKey) connectorReads++;
    if (locked) {
      lockedReads++;
      throw StateError('Secret storage requires an unlocked session.');
    }
    return m[key];
  }

  @override
  Future<void> write(String key, String value) async {
    if (locked) throw StateError('Secret storage requires an unlocked session.');
    m[key] = value;
  }

  @override
  Future<void> delete(String key) async => m.remove(key);
}

class _Security extends AppSecurityNotifier {
  _Security(this._unlocked);
  final bool _unlocked;

  @override
  AppSecurityState build() =>
      AppSecurityState(isPasswordConfigured: true, isUnlocked: _unlocked);

  void set({required bool unlocked}) => state = state.copyWith(isUnlocked: unlocked);
}

class _ExistingWallet extends WalletNotifier {
  @override
  FutureOr<WalletState> build() => const WalletState(hasWallet: true);

  /// The wallet was wiped (uninstall, lost-password reset).
  void wipe() => state = const AsyncData(WalletState(hasWallet: false));
}

class _Accounts extends AccountNotifier {
  @override
  FutureOr<AccountState> build() => _accounts;
}

const _accounts = AccountState(
  accounts: [AccountInfo(uuid: 'acct-1', name: 'Account 1', order: 0, isSeedAnchor: true)],
  activeAccountUuid: 'acct-1',
  activeAddress: 'u1active',
);

class _Uris extends IncomingUriService {
  final _c = StreamController<String>.broadcast();
  @override
  Stream<String> get uriStream => _c.stream;
  @override
  Future<void> initialize() async {}
  @override
  Future<void> dispose() async => _c.close();

  /// Another app opens Vizor's zeconnect link with [fragment].
  void handOver(String fragment) => _c.add('${VizorDeepLink.zeconnectLinkPrefix}#$fragment');
}

/// What the review screen asked of its pay seam.
class _Calls {
  final released = <PreparedPayment>[];
  final paid = <PreparedPayment>[];
}

PreparedPayment _prepared(IncomingRequest r) => PreparedPayment(
  request: r,
  payments: [
    for (final p in r.payments)
      ReviewPayment(address: p.address, amountZat: p.amountZat, label: p.label),
  ],
  accountUuid: 'acct-1',
  sendFlowId: 'zeconnect-test',
  proposal: rust_sync.ProposalResult(
    proposalId: BigInt.from(7),
    needsSaplingParams: false,
    feeZatoshi: BigInt.from(15000),
  ),
);

ZeconnectPayDeps _seam(_Calls calls) => ZeconnectPayDeps(
  prepare: (ref, hub, r) async => (_prepared(r), null),
  release: (ref, p) async => calls.released.add(p),
  pay: (ref, hub, p) async {
    calls.paid.add(p);
    return const PayEnd(BuiltUnsent(reason: 'not modelled.'));
  },
);

/// The host under test, the app side of the pairing, and what it watches.
class _Rig {
  _Rig(this.router, this.container, this.secrets, this.security, this.wallet, this.session, this.mailbox,
      this.calls);
  final GoRouter router;
  final ProviderContainer container;
  final _Secrets secrets;
  final _Security security;
  final _ExistingWallet wallet;
  final ffi.Session session;
  final Mailbox mailbox;
  final _Calls calls;

  ZeconnectHub get hub => container.read(zeconnectHubProvider);
  String get location => router.routerDelegate.currentConfiguration.uri.path;
}

void main() {
  group('where a review may open by itself', () {
    test('waits where a gift card waits, and over splash, unlock and Payment Links', () {
      for (final at in [
        '/',
        '/unlock',
        '/payment-links',
        '/send',
        '/send/review',
        '/swap',
        '/pay',
        '/welcome',
        '/onboarding/secret-passphrase',
        '/import',
        '/lost-password',
        '/settings/change-password',
      ]) {
        expect(zeconnectReviewBlockedAt(at, paymentRequestCardPresented: false), isTrue, reason: at);
      }
      // A live ZIP-321 request card is a task in progress on any route.
      expect(zeconnectReviewBlockedAt('/home', paymentRequestCardPresented: true), isTrue);
    });

    test('opens on Home, Activity, Settings and Connect an app', () {
      for (final at in ['/home', '/activity', '/settings', '/connect-app']) {
        expect(zeconnectReviewBlockedAt(at, paymentRequestCardPresented: false), isFalse, reason: at);
      }
    });
  });

  group('over the core and a mailbox', () {
    TestMailbox? server;
    setUpAll(() async {
      if (skipCore != null) return;
      loadZeconnectLibrary(hostLibraryPath: '$zc/ffi/target/debug/libzeconnect_ffi.dylib');
      markZeconnectLoadedForTest();
      HttpOverrides.global = null;
      server = await startTestMailbox('$zc/mailbox/target/debug/zeconnect-mailbox', port);
    });
    tearDownAll(() => server?.kill());

    /// Pairs a hub over [secrets] with an app played through the binding,
    /// then drops that hub as a relaunch would: the pairing is in the store.
    Future<(ffi.Session, Mailbox)> pairStored(WidgetTester t, _Secrets secrets) async {
      final route = server!.route;
      final mailbox = Mailbox(route);
      ffi.Session? session;
      await t.runAsync(() async {
        final c = ProviderContainer(overrides: [
          rpcEndpointProvider.overrideWith(_Rpc.new),
          zeconnectHubProvider.overrideWith((ref) {
            final hub = ZeconnectHub(ref, secrets: secrets, httpClient: directMailboxClient);
            ref.onDispose(hub.dispose);
            return hub;
          }),
        ]);
        final hub = c.read(zeconnectHubProvider);
        final pairing = ffi.AppPairing.create(
            route, const ffi.AppHello(appName: 'Splitz', maxZat: 2100000000000000, returnLink: null), now(), 300);
        final m0 = pairing.msg0();
        await mailbox.put(m0.id, m0.frame);
        expect(await hub.pair(pairing.offer().text), isA<Done<String>>());
        final id = pairing.offer().msg1Id;
        for (var i = 0; i < 100 && session == null; i++) {
          final f = await mailbox.get(id);
          if (f != null) {
            final p = pairing.onMsg1(ffi.Fetched(id: id, frame: f), now());
            session = pairing.session();
            await mailbox.put(p.msg2.id, p.msg2.frame);
          } else {
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
        }
        for (var i = 0; i < 100 && hub.connector!.phase != WalletPhase.confirming; i++) {
          await hub.connector!.poll();
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(await hub.confirm('acct-1'), isA<Done<void>>());
        c.dispose();
      });
      expect(secrets.m.containsKey(kZeconnectConnectorKey), isTrue);
      return (session!, mailbox);
    }

    Future<_Rig> pumpHost(
      WidgetTester t, {
      required bool unlocked,
      required String at,
    }) async {
      HttpOverrides.global = null; // testWidgets answers every request 400
      final secrets = _Secrets();
      final (session, mailbox) = await pairStored(t, secrets);
      secrets
        ..reads = 0
        ..connectorReads = 0
        ..locked = !unlocked;
      final security = _Security(unlocked);
      final wallet = _ExistingWallet();
      final calls = _Calls();
      final uris = _Uris();
      addTearDown(uris.dispose);
      final router = GoRouter(
        initialLocation: at,
        routes: [
          for (final path in const ['/home', '/unlock', '/send', '/connect-app'])
            GoRoute(path: path, builder: (_, _) => Scaffold(body: Text('screen $path'))),
        ],
      );
      addTearDown(router.dispose);
      final container = ProviderContainer(overrides: [
        appBootstrapProvider.overrideWithValue(AppBootstrapState(
          initialLocation: at,
          initialAccountState: _accounts,
          initialSyncSnapshot: AppSyncSnapshot.empty,
          network: 'test',
          rpcEndpointConfig: defaultRpcEndpointConfig('test'),
          themeMode: ThemeMode.dark,
          privacyModeEnabled: false,
          isPasswordConfigured: true,
          isUnlocked: unlocked,
          passwordRotationRecoveryFailed: false,
        )),
        appSecurityProvider.overrideWith(() => security),
        walletProvider.overrideWith(() => wallet),
        accountProvider.overrideWith(_Accounts.new),
        syncProvider.overrideWith(FakeSyncNotifier.new),
        incomingUriServiceProvider.overrideWithValue(uris),
        rpcEndpointProvider.overrideWith(_Rpc.new),
        zeconnectPayDepsProvider.overrideWithValue(_seam(calls)),
        zeconnectHubProvider.overrideWith((ref) {
          final hub = ZeconnectHub(ref, secrets: secrets, httpClient: directMailboxClient);
          ref.onDispose(hub.dispose);
          return hub;
        }),
      ]);
      await t.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp.router(
          routerConfig: router,
          localizationsDelegates: appLocalizationsDelegates,
          builder: (context, child) => AppTheme(
            data: AppThemeData.dark,
            child: buildIncomingLinkHostForTest(router: router, child: child!),
          ),
        ),
      ));
      await settleFor(t);
      return _Rig(router, container, secrets, security, wallet, session, mailbox, calls);
    }

    Future<Uint8List> request(WidgetTester t, _Rig rig, {int amountZat = 100000}) async {
      late Uint8List id;
      await t.runAsync(() async {
        final sent = rig.session.requestPayment([
          ffi.PaymentSpec(address: orchardUa2, amountZat: amountZat, label: 'Asha'),
          const ffi.PaymentSpec(address: orchardSaplingUa4, amountZat: 200000, label: null),
        ], now() + 3600);
        await rig.mailbox.put(sent.outgoing.id, sent.outgoing.frame);
        id = sent.requestId;
      });
      return id;
    }

    /// Fetches until the hub holds [n] requests.
    Future<void> fetch(WidgetTester t, _Rig rig, int n) async {
      await t.runAsync(() async {
        for (var i = 0; i < 100 && rig.hub.connector!.requests.length < n; i++) {
          await rig.hub.connector!.poll();
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      });
      expect(rig.hub.connector!.requests, hasLength(n));
    }

    Finder review(Uint8List id) => find.byKey(Key('zeconnect_review_${hexOf(id)}'));
    final anyReview = find.byType(ZeconnectReviewScreen);

    Future<void> go(WidgetTester t, _Rig rig, String to) async {
      rig.router.go(to);
      await settleFor(t);
    }

    Future<void> close(WidgetTester t, _Rig rig) async {
      rig.mailbox.close();
      await t.pumpWidget(const SizedBox());
      rig.container.dispose();
      await t.pump(const Duration(seconds: 16)); // an in-flight GET's timeout
    }

    testWidgets('unlock opens the stored pairing once; nothing is read while locked', (t) async {
      final rig = await pumpHost(t, unlocked: false, at: '/unlock');
      expect(rig.hub.connector, isNull);
      expect(rig.secrets.reads, 0);
      // A locked wallet off the unlock route still reads nothing.
      await go(t, rig, '/home');
      expect(rig.hub.connector, isNull);
      expect(rig.secrets.reads, 0);
      await go(t, rig, '/unlock');
      // Unlocked, still on the unlock route: unlock owns the navigation.
      rig.secrets.locked = false;
      rig.security.set(unlocked: true);
      await settleFor(t);
      expect(rig.hub.connector, isNull);
      expect(rig.secrets.reads, 0);
      await go(t, rig, '/home');
      expect(rig.hub.connector?.phase, WalletPhase.paired);
      expect(rig.secrets.connectorReads, 1);
      await go(t, rig, '/send');
      await go(t, rig, '/home');
      expect(rig.secrets.connectorReads, 1);
      // Locked again: polling stops and route changes read nothing.
      rig.security.set(unlocked: false);
      rig.secrets.locked = true;
      await go(t, rig, '/unlock');
      await go(t, rig, '/home');
      expect(rig.secrets.lockedReads, 0);
      await close(t, rig);
    }, skip: skipCore != null, timeout: const Timeout(Duration(minutes: 2)));

    String offer() {
      final pairing = ffi.AppPairing.create(
          server!.route, const ffi.AppHello(appName: 'Other', maxZat: 1, returnLink: null), now(), 300);
      addTearDown(pairing.close);
      return pairing.offer().text;
    }

    _Uris uris(_Rig rig) => rig.container.read(incomingUriServiceProvider) as _Uris;
    ZeconnectHandoff? waiting(_Rig rig) => rig.container.read(zeconnectHandoffIntakeProvider);

    testWidgets('an offer handed over while locked opens Connect an app after the unlock, not before', (t) async {
      final rig = await pumpHost(t, unlocked: false, at: '/unlock');
      uris(rig).handOver(offer());
      // Neither a wake nor a return text takes its place.
      uris(rig).handOver('zeconnect1w');
      uris(rig).handOver('zeconnect1r:${'A' * 43}');
      await settleFor(t);
      expect((rig.location, rig.hub.connector), ('/unlock', null));
      rig.secrets.locked = false;
      rig.security.set(unlocked: true);
      await settleFor(t);
      expect(rig.location, '/unlock', reason: 'unlock owns the navigation');
      await go(t, rig, '/home');
      expect(find.text('screen /connect-app'), findsOneWidget);
      expect(waiting(rig), isA<ZeconnectHandoffOffer>());
      expect(rig.secrets.lockedReads, 0);
      await close(t, rig);
    }, skip: skipCore != null, timeout: const Timeout(Duration(minutes: 2)));

    testWidgets('an offer under a privacy lock waits for it; a second one meanwhile refuses both', (t) async {
      final rig = await pumpHost(t, unlocked: true, at: '/home');
      final lock = rig.container.read(ironwoodMigrationPrivacyLockProvider.notifier)..lock();
      uris(rig).handOver(offer());
      await settleFor(t);
      expect(find.text('screen /connect-app'), findsNothing);
      expect(waiting(rig), isA<ZeconnectHandoffOffer>());
      uris(rig).handOver(offer());
      await settleFor(t);
      lock.clear();
      await settleFor(t);
      expect(find.text('screen /connect-app'), findsOneWidget);
      expect(waiting(rig), isA<ZeconnectHandoffConcurrent>());
      await close(t, rig);
    }, skip: skipCore != null, timeout: const Timeout(Duration(minutes: 2)));

    testWidgets('while connected, no wake, return text or junk of another app opens a screen or ends it', (t) async {
      final rig = await pumpHost(t, unlocked: true, at: '/home');
      for (final no in ['zeconnect1w', 'zeconnect1r:${'A' * 43}', 'junk', '']) {
        uris(rig).handOver(no);
        await settleFor(t);
      }
      expect(find.text('screen /home'), findsOneWidget);
      expect(find.text('screen /connect-app'), findsNothing);
      expect((waiting(rig), rig.hub.paired), (null, true));
      await close(t, rig);
    }, skip: skipCore != null, timeout: const Timeout(Duration(minutes: 2)));

    testWidgets('a request arriving on Home opens its review screen', (t) async {
      final rig = await pumpHost(t, unlocked: true, at: '/home');
      expect(rig.hub.connector?.phase, WalletPhase.paired);
      expect(anyReview, findsNothing);
      final r1 = await request(t, rig);
      await fetch(t, rig, 1);
      await settleFor(t);
      expect(review(r1), findsOneWidget);
      expect(find.text('Review payment'), findsOneWidget);
      expect(rig.location, '/home');
      await close(t, rig);
    }, skip: skipCore != null, timeout: const Timeout(Duration(minutes: 2)));

    testWidgets('a request sent while locked is shown after unlock, not before', (t) async {
      final rig = await pumpHost(t, unlocked: false, at: '/unlock');
      final r1 = await request(t, rig);
      await settleFor(t);
      expect(rig.hub.connector, isNull);
      expect(anyReview, findsNothing);
      // Unlocked on the unlock route: opened and fetched only after the
      // route change, and the review waits for it.
      rig.secrets.locked = false;
      rig.security.set(unlocked: true);
      await settleFor(t);
      expect(rig.hub.connector, isNull);
      await go(t, rig, '/home');
      await fetch(t, rig, 1);
      await settleFor(t);
      expect(review(r1), findsOneWidget);
      expect(rig.secrets.lockedReads, 0);
      await close(t, rig);
    }, skip: skipCore != null, timeout: const Timeout(Duration(minutes: 2)));

    testWidgets('a request arriving during a send waits until the send is left', (t) async {
      final rig = await pumpHost(t, unlocked: true, at: '/send');
      final r1 = await request(t, rig);
      await fetch(t, rig, 1);
      await settleFor(t);
      expect(anyReview, findsNothing);
      expect(find.text('screen /send'), findsOneWidget);
      await go(t, rig, '/home');
      expect(review(r1), findsOneWidget);
      await close(t, rig);
    }, skip: skipCore != null, timeout: const Timeout(Duration(minutes: 2)));

    testWidgets('a request is opened once; a second waits for the first to close', (t) async {
      final rig = await pumpHost(t, unlocked: true, at: '/home');
      final r1 = await request(t, rig);
      final r2 = await request(t, rig, amountZat: 300000);
      await fetch(t, rig, 2);
      await settleFor(t);
      expect(review(r1), findsOneWidget);
      expect(review(r2), findsNothing);
      expect(anyReview, findsOneWidget);
      // Back from r1 unanswered: r2 opens, r1 is not opened again. The
      // review's back is its top bar's, as on the send flow's review.
      final back = find.byWidgetPredicate((w) => w.runtimeType.toString() == '_BackButton');
      await t.tap(back);
      await settleFor(t, until: review(r2));
      expect(review(r2), findsOneWidget);
      expect(review(r1), findsNothing);
      await t.tap(back);
      await settleFor(t);
      expect(anyReview, findsNothing);
      await go(t, rig, '/send');
      await go(t, rig, '/home');
      expect(anyReview, findsNothing);
      // Both stay unanswered, in the Connect an app list.
      expect(rig.hub.connector!.requests.map((r) => r.requestIdHex), [hexOf(r1), hexOf(r2)]);
      await close(t, rig);
    }, skip: skipCore != null, timeout: const Timeout(Duration(minutes: 2)));

    testWidgets('a request has one review at a time, whoever opens it', (t) async {
      // A review pushed from the list claims its request before it mounts:
      // the review opened for the person, on another navigator, is not
      // pushed as well.
      final rig = await pumpHost(t, unlocked: true, at: '/send');
      final r1 = await request(t, rig);
      await fetch(t, rig, 1);
      await settleFor(t);
      expect(anyReview, findsNothing);
      expect(rig.hub.claimReview(hexOf(r1)), isTrue);
      expect(rig.hub.claimReview(hexOf(r1)), isFalse, reason: 'claimed once');
      await go(t, rig, '/home');
      await settleFor(t);
      expect(anyReview, findsNothing);
      await close(t, rig);
      // A mounted review holds its request; once closed it may be opened again.
      final rig2 = await pumpHost(t, unlocked: true, at: '/home');
      final r2 = await request(t, rig2);
      await fetch(t, rig2, 1);
      await settleFor(t);
      expect(review(r2), findsOneWidget);
      expect(rig2.hub.claimReview(hexOf(r2)), isFalse);
      await t.tap(find.byWidgetPredicate((w) => w.runtimeType.toString() == '_BackButton'));
      await settleFor(t);
      expect(anyReview, findsNothing);
      expect(rig2.hub.claimReview(hexOf(r2)), isTrue);
      await close(t, rig2);
    }, skip: skipCore != null, timeout: const Timeout(Duration(minutes: 2)));

    /// The person switches to another app and back.
    Future<void> leaveAndReturn(WidgetTester t) async {
      for (final s in const [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        t.binding.handleAppLifecycleStateChanged(s);
      }
      await settleFor(t);
    }

    /// One poll, however many requests it brings.
    Future<void> pollOnce(WidgetTester t, _Rig rig, Uint8List id) async {
      await t.runAsync(() async {
        for (var i = 0;
            i < 100 && !rig.hub.connector!.requests.any((r) => r.requestIdHex == hexOf(id));
            i++) {
          await rig.hub.connector!.poll();
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      });
      await settleFor(t);
    }

    Future<void> press(WidgetTester t, String key) async {
      await t.ensureVisible(find.byKey(Key(key)));
      await t.pump();
      await tapConsent(t, key);
    }

    final status = find.byKey(const Key('zeconnect_status_title'));

    testWidgets('a declined review makes way for the next request once the person comes back', (t) async {
      final rig = await pumpHost(t, unlocked: true, at: '/home');
      final r1 = await request(t, rig);
      await pollOnce(t, rig, r1);
      await press(t, 'zeconnect_decline');
      await settleFor(t, until: status);
      expect(find.text('Declined'), findsOneWidget);
      // Left and returned to with nothing waiting: the end stays.
      await leaveAndReturn(t);
      expect(status, findsOneWidget);
      final r2 = await request(t, rig, amountZat: 300000);
      await pollOnce(t, rig, r2);
      expect(review(r2), findsOneWidget);
      expect(status, findsNothing);
      expect(rig.calls.paid, isEmpty);
      await close(t, rig);
    }, skip: skipCore != null, timeout: const Timeout(Duration(minutes: 2)));

    testWidgets('a request arriving while the end is being read waits for Done', (t) async {
      final rig = await pumpHost(t, unlocked: true, at: '/home');
      final r1 = await request(t, rig);
      await pollOnce(t, rig, r1);
      await press(t, 'zeconnect_decline');
      await settleFor(t, until: status);
      final r2 = await request(t, rig, amountZat: 300000);
      await pollOnce(t, rig, r2);
      expect(status, findsOneWidget);
      expect(review(r2), findsNothing);
      // Already waiting when the person returns: shown then.
      await leaveAndReturn(t);
      expect(review(r2), findsOneWidget);
      await close(t, rig);
    }, skip: skipCore != null, timeout: const Timeout(Duration(minutes: 2)));

    testWidgets('an end that warns against paying again stays until Done', (t) async {
      final rig = await pumpHost(t, unlocked: true, at: '/home');
      final r1 = await request(t, rig);
      await pollOnce(t, rig, r1);
      // The pay seam answers built, not sent.
      await press(t, 'zeconnect_approve');
      await settleFor(t, until: status);
      expect(find.text('Not confirmed sent'), findsOneWidget);
      final r2 = await request(t, rig, amountZat: 300000);
      await pollOnce(t, rig, r2);
      await leaveAndReturn(t);
      expect(find.text('Not confirmed sent'), findsOneWidget);
      expect(review(r2), findsNothing);
      await t.tap(find.byKey(const Key('zeconnect_done')));
      await settleFor(t, until: review(r2));
      expect(review(r2), findsOneWidget);
      await close(t, rig);
    }, skip: skipCore != null, timeout: const Timeout(Duration(minutes: 2)));

    testWidgets('a review not yet decided is left alone when the person comes back', (t) async {
      final rig = await pumpHost(t, unlocked: true, at: '/home');
      final r1 = await request(t, rig);
      await pollOnce(t, rig, r1);
      final r2 = await request(t, rig, amountZat: 300000);
      await pollOnce(t, rig, r2);
      await leaveAndReturn(t);
      expect(review(r1), findsOneWidget);
      expect(review(r2), findsNothing);
      await close(t, rig);
    }, skip: skipCore != null, timeout: const Timeout(Duration(minutes: 2)));

    testWidgets('a wiped wallet drops the open pairing and opens nothing after', (t) async {
      final rig = await pumpHost(t, unlocked: true, at: '/home');
      final before = rig.hub.connector;
      expect(before?.phase, WalletPhase.paired);
      rig.wallet.wipe();
      await settleFor(t);
      expect(rig.hub.connector, isNull);
      await go(t, rig, '/send');
      await go(t, rig, '/home');
      expect(rig.hub.connector, isNull);
      expect(rig.secrets.connectorReads, 1);
      await close(t, rig);
    }, skip: skipCore != null, timeout: const Timeout(Duration(minutes: 2)));

    testWidgets('declining on the opened review tells the app declined', (t) async {
      t.view.physicalSize = const Size(430, 1800);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final rig = await pumpHost(t, unlocked: true, at: '/home');
      final r1 = await request(t, rig);
      await fetch(t, rig, 1);
      await settleFor(t, until: find.byKey(const Key('zeconnect_fee')));
      expect(review(r1), findsOneWidget);
      await t.tap(find.byKey(const Key('zeconnect_decline')));
      ffi.Event? ev;
      for (var i = 0; i < 100 && ev == null; i++) {
        await t.pump(const Duration(milliseconds: 50));
        ev = await t.runAsync<ffi.Event?>(() async {
          for (final id in rig.session.pollIds(4).ids) {
            final f = await rig.mailbox.get(id);
            if (f == null) continue;
            final e = rig.session.receive(ffi.Fetched(id: id, frame: f));
            await rig.mailbox.delete(id);
            if (e is ffi.EventPairingConfirmed) continue;
            return e;
          }
          await Future<void>.delayed(const Duration(milliseconds: 20));
          return null;
        });
      }
      final res = (ev! as ffi.EventPaymentResult).result;
      expect(res.status, ffi.ResultStatus.declined);
      expect(hexOf(res.requestId), hexOf(r1));
      expect(rig.calls.released, hasLength(1));
      expect(rig.calls.paid, isEmpty);
      await settleFor(t, until: find.byKey(const Key('zeconnect_answer')));
      expect(find.byKey(const Key('zeconnect_answer')), findsOneWidget);
      await close(t, rig);
    }, skip: skipCore != null, timeout: const Timeout(Duration(minutes: 2)));
  });
}

/// Pumps frames while real async work (the store, the core) completes;
/// stops early once [until] is found.
Future<void> settleFor(WidgetTester t, {Finder? until}) async {
  for (var i = 0; i < 40 && (until == null || until.evaluate().isEmpty); i++) {
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await t.pump(const Duration(milliseconds: 20));
  }
}
