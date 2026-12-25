// The hub over the real zeconnect core and a real mailbox; the app side is
// played through the package's binding. Needs the zeconnect host library
// and mailbox binary:
//
//   fvm flutter test test/features/zeconnect/zeconnect_hub_test.dart \
//     --dart-define=VIZOR_ZECONNECT=true --dart-define=ZC=<zeconnect checkout>
import 'dart:typed_data';
import 'dart:ui' show Locale;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:zcash_wallet/src/core/config/rpc_endpoint_config.dart';
import 'package:zcash_wallet/src/core/l10n/l10n.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_hub.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_native.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_store.dart';
import 'package:zcash_wallet/src/providers/rpc_endpoint_provider.dart';
import 'package:zeconnect_wallet/src/ffi/zeconnect_ffi.dart' as ffi;
import 'package:zeconnect_wallet/src/mailbox.dart' show Mailbox;
import 'package:zeconnect_wallet/testing.dart' show TestMailbox, startTestMailbox;
import 'package:zeconnect_wallet/zeconnect_wallet.dart';

import '../../support/test_l10n.dart';

import '../../support/direct_mailbox_client.dart';
import 'support/signing.dart';

const zc = String.fromEnvironment('ZC');
// The directory listens on port, its Oblivious HTTP relay on port + 1.
const port = 18763;
// Test-network addresses (zeconnect ffi `fixture_addresses`).
const orchardUa2 =
    'utest1dgxp9ecyjckf62qra442g6dhhsgn6eer85eje7d279zjnyawqmh8dp70lrx82advlw5es3d5c3meyh39rc50c55xyeh6clmugg5hgwga';
const orchardSaplingUa4 =
    'utest1ynl5yltk5cqjkpvxly9539zpe9ljv96zy8d9ghz7hyh6tjsqplrzssp8e0np9fpwfjkkfrz762rh3ym3plk54qw8nadt7axhq3ydqzkpepys6sfx4zhlacjay0aheg8y509ms9qfgukm53chhzely846cas4k2q2u4gguyvuluujr3g7';
const explorer =
    '64f0bd7fe30ce23753358fe3a2dc835b8fba9c0274c4e2c54a6f73114cb55639';

int now() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

class _Rpc extends RpcEndpointNotifier {
  _Rpc(this.network);
  final String network;
  @override
  RpcEndpointConfig build() =>
      RpcEndpointConfig(networkName: network, lightwalletdUrl: 'https://rpc.example:443');
}

class _Secrets implements SecretStrings {
  final m = <String, String>{};
  @override
  Future<String?> read(String key) async => m[key];
  @override
  Future<void> write(String key, String value) async => m[key] = value;
  @override
  Future<void> delete(String key) async => m.remove(key);
}

String _hex(Uint8List id) => hexOf(id);

/// The hub's client over a network that can be [offline].
class _Network {
  bool offline = false;
  int requests = 0;
  http.Client client() => _NetworkClient(this, directMailboxClient());
}

class _NetworkClient extends http.BaseClient {
  _NetworkClient(this._network, this._inner);
  final _Network _network;
  final http.Client _inner;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    _network.requests++;
    if (_network.offline) throw http.ClientException('offline', request.url);
    return _inner.send(request);
  }

  @override
  void close() => _inner.close();
}

/// The app side, played through the binding; every mailbox operation goes
/// through the package's [Mailbox] over the offer's route (CONNECT §3.1).
class _App {
  _App(this.route, {this.returnLink}) : mailbox = Mailbox(route);
  final ffi.MailboxRoute route;

  /// Sent in AppHello (§2.2): the app asks to be returned to.
  final String? returnLink;
  bool handoff = false;
  final Mailbox mailbox;
  late ffi.AppPairing pairing;
  late ffi.Session session;

  Future<Uint8List?> get(Uint8List id) => mailbox.get(id);

  Future<void> put(Uint8List id, Uint8List f) => mailbox.put(id, f);

  Future<String> offer() async {
    pairing = ffi.AppPairing.create(
        route, ffi.AppHello(appName: 'Splitz', maxZat: 2100000000000000, returnLink: returnLink), now(), 300);
    final m0 = pairing.msg0();
    await put(m0.id, m0.frame);
    return pairing.offer().text;
  }

  Future<bool> acceptMsg1() async {
    final id = pairing.offer().msg1Id;
    final f = await get(id);
    if (f == null) return false;
    final paired = pairing.onMsg1(ffi.Fetched(id: id, frame: f), now());
    handoff = paired.handoff;
    session = pairing.session();
    await put(paired.msg2.id, paired.msg2.frame);
    return true;
  }

  Future<Uint8List> request() async {
    final sent = session.requestPayment(const [
      ffi.PaymentSpec(address: orchardUa2, amountZat: 1000, label: 'Alice'),
      ffi.PaymentSpec(address: orchardSaplingUa4, amountZat: 2000, label: null),
    ], now() + 3600);
    await put(sent.outgoing.id, sent.outgoing.frame);
    return sent.requestId;
  }

  Future<ffi.Event?> next({int tries = 100}) async {
    for (var i = 0; i < tries; i++) {
      for (final id in session.pollIds(4).ids) {
        final f = await get(id);
        if (f == null) continue;
        final ev = session.receive(ffi.Fetched(id: id, frame: f));
        await mailbox.delete(id);
        if (ev is ffi.EventPairingConfirmed) continue;
        return ev;
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    return null;
  }
}

void main() {
  TestMailbox? server;
  setUpAll(() async {
    if (zc.isEmpty) return;
    loadZeconnectLibrary(hostLibraryPath: '$zc/ffi/target/debug/libzeconnect_ffi.dylib');
    markZeconnectLoadedForTest();
    server = await startTestMailbox('$zc/mailbox/target/debug/zeconnect-mailbox', port);
  });
  tearDownAll(() => server?.kill());

  (ProviderContainer, ZeconnectHub) open(
    _Secrets s, {
    String network = 'test',
    http.Client Function() httpClient = directMailboxClient,
  }) {
    final p = Provider<ZeconnectHub>((ref) {
      final hub = ZeconnectHub(ref, secrets: s, httpClient: httpClient, ledger: FakeLedger());
      ref.onDispose(hub.dispose);
      return hub;
    });
    final c = ProviderContainer(overrides: [rpcEndpointProvider.overrideWith(() => _Rpc(network))]);
    return (c, c.read(p));
  }

  Future<void> pollUntil(ZeconnectHub hub, bool Function() done) async {
    for (var i = 0; i < 100 && !done(); i++) {
      await hub.connector!.poll();
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(done(), isTrue);
  }

  test('each reason connecting apps cannot run reads in the shown language', () {
    final ko = lookupAppLocalizations(const Locale('ko'));
    for (final (unavailable, english) in [
      (
        const ZeconnectUnavailable(ZeconnectUnavailableKind.notInBuild),
        'Connecting apps is not part of this build.',
      ),
      (
        const ZeconnectUnavailable(ZeconnectUnavailableKind.notOnDevice),
        'Connecting apps is not available on this device.',
      ),
      (
        const ZeconnectUnavailable(ZeconnectUnavailableKind.network),
        'Connecting apps works on mainnet and testnet only.',
      ),
      (
        const ZeconnectUnavailable(
          ZeconnectUnavailableKind.savedConnectionUnreadable,
          'bad record',
        ),
        'The saved connection could not be read: bad record',
      ),
    ]) {
      expect(zeconnectUnavailableText(testL10n, unavailable), english);
      final korean = zeconnectUnavailableText(ko, unavailable);
      expect(korean, isNot(english));
      expect(korean, matches(RegExp('[가-힣]')));
    }
    // The cause is carried into the text, in every language.
    expect(
      zeconnectUnavailableText(
        ko,
        const ZeconnectUnavailable(
          ZeconnectUnavailableKind.savedConnectionUnreadable,
          'bad record',
        ),
      ),
      contains('bad record'),
    );
  });

  test('a regtest wallet is told it cannot pair, and opens nothing', () async {
    final (c, hub) = open(_Secrets(), network: 'regtest');
    await hub.ensureOpen();
    expect(hub.connector, isNull);
    expect(hub.unavailable?.kind, ZeconnectUnavailableKind.network);
    expect(
      zeconnectUnavailableText(testL10n, hub.unavailable!),
      'Connecting apps works on mainnet and testnet only.',
    );
    c.dispose();
    // An honest network opens.
    final (c2, hub2) = open(_Secrets());
    await hub2.ensureOpen();
    expect(hub2.connector, isNotNull);
    c2.dispose();
  }, skip: zc.isEmpty ? 'needs --dart-define=ZC=<zeconnect checkout>' : null);

  test('§2.2: a handed-over offer from an app that shared its identity is approved without '
      'a code, and the return confirms it at the app; otherwise codes', () async {
    const link = 'https://app.example/zeconnect/return';
    for (final (handedOver, pkg, wantHandoff) in [
      (true, 'org.example.app', true),
      (true, null, false), // the launching package is unknown
      (false, 'org.example.app', false), // scanned: no return
    ]) {
      final app = _App(server!.route, returnLink: link);
      final (c, hub) = open(_Secrets());
      // what a listener (the Connect screen) sees when the wake is announced
      var announced = false;
      String? pkgAtWake;
      void onHub() {
        if (!announced && hub.connector?.wake != null) {
          announced = true;
          pkgAtWake = hub.returnPackage;
        }
      }
      hub.addListener(onHub);
      expect(await hub.pair(await app.offer(), handedOver: handedOver, returnPackage: pkg),
          isA<Done<String>>());
      hub.removeListener(onHub);
      final why = '$handedOver $pkg';
      expect((announced, pkgAtWake), wantHandoff ? (true, pkg) : (false, null), reason: why);
      // §2.2 turns: once message 1 is stored the wallet wakes the app, and
      // reads message 2 only when it is in front again
      final wake = hub.connector!.takeWake();
      expect(wake?.link, wantHandoff ? '$link#zeconnect1w' : null, reason: why);
      for (var i = 0; i < 100 && !await app.acceptMsg1(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      if (wake != null) {
        await hub.connector!.poll();
        expect(hub.connector!.phase, WalletPhase.handshaking, reason: '$why: parked until woken');
        await hub.connector!.onForeground();
      }
      await pollUntil(hub, () => hub.connector!.phase == WalletPhase.confirming);
      expect(hub.connector!.handoff, wantHandoff, reason: why);
      expect(app.handoff, wantHandoff, reason: why);
      expect(hub.returnPackage, handedOver ? pkg : null, reason: why);
      // The hub runs on the wall clock: the handshake takes a moment.
      final left = hub.connector!.approveSecondsLeft;
      expect(left == null ? null : left >= 110 && left <= 120, wantHandoff ? isTrue : null, reason: why);
      final o = await hub.confirm('acct-1');
      final ret = (o as Done<HandoffReturn?>).value;
      expect(ret != null, wantHandoff, reason: why);
      if (ret != null) {
        expect(app.pairing.confirmHandoffExtra(ret.retText), isTrue);
        expect(ret.link, startsWith('$link#'));
      }
      c.dispose();
    }
  }, skip: zc.isEmpty ? 'needs --dart-define=ZC=<zeconnect checkout>' : null);

  test('a wake while paired reads the request at once; unpaired it reads nothing', () async {
    final (idle, idleHub) = open(_Secrets());
    expect(await idleHub.pollOnWake(), isFalse, reason: 'no pairing is open');
    idle.dispose();

    final secrets = _Secrets();
    final app = _App(server!.route);
    final (c, hub) = open(secrets);
    expect(await hub.pair(await app.offer()), isA<Done<String>>());
    for (var i = 0; i < 100 && !await app.acceptMsg1(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    await pollUntil(hub, () => hub.connector!.phase == WalletPhase.confirming);
    expect(await hub.pollOnWake(), isFalse, reason: 'confirming is not paired');
    expect(await hub.confirm('acct-1'), isA<Done<void>>());

    final r = await app.request();
    expect(hub.connector!.requests, isEmpty);
    expect(await hub.pollOnWake(), isTrue);
    expect(hub.connector!.requests.map((q) => q.requestIdHex), [_hex(r)]);

    // Locked: a wake reads nothing; unlocking polls and reads the request.
    hub.pause();
    final r2 = await app.request();
    expect(await hub.pollOnWake(), isFalse, reason: 'the wallet is locked');
    expect(hub.connector!.requests.map((q) => q.requestIdHex), [_hex(r)]);
    await hub.openForRequests();
    // only waits: the hub's own polling, restarted by the unlock, reads it
    for (var i = 0; i < 200 && hub.connector!.requests.length < 2; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(hub.connector!.requests.map((q) => q.requestIdHex), [_hex(r), _hex(r2)]);
    expect(await hub.pollOnWake(), isTrue, reason: 'unlocked again');

    // Locked while an open is under way: the open does not resume polling.
    final opening = hub.ensureOpen();
    hub.pause();
    await opening;
    expect(await hub.pollOnWake(), isFalse, reason: 'locked during the open');
    await hub.ensureOpen();
    expect(await hub.pollOnWake(), isTrue, reason: 'an open after the unlock polls');
    c.dispose();
    app.mailbox.close();
  }, timeout: const Timeout(Duration(minutes: 2)),
      skip: zc.isEmpty ? 'needs --dart-define=ZC=<zeconnect checkout>' : null);

  group('a disconnect made offline', () {
    late _Secrets secrets;
    late _Network network;
    late _App app;
    late ProviderContainer c;
    late ZeconnectHub hub;

    /// Pairs, then disconnects with the mailbox out of reach.
    setUp(() async {
      if (zc.isEmpty) return;
      secrets = _Secrets();
      network = _Network();
      app = _App(server!.route);
      (c, hub) = open(secrets, httpClient: network.client);
      expect(await hub.pair(await app.offer()), isA<Done<String>>());
      for (var i = 0; i < 100 && !await app.acceptMsg1(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await pollUntil(hub, () => hub.connector!.phase == WalletPhase.confirming);
      expect(await hub.confirm('acct-1'), isA<Done<void>>());
      network.offline = true;
      expect(await hub.disconnect(), isA<Deferred<void>>());
      expect(hub.connector!.phase, WalletPhase.idle);
      expect(hub.connector!.outboxLength, 1);
    });
    tearDown(() {
      if (zc.isEmpty) return;
      c.dispose();
      app.mailbox.close();
    });

    /// Only waits: the hub's own polling sends the Revoke, and then ends.
    Future<void> expectSentThenQuiet() async {
      expect(await app.next(), isA<ffi.EventRevoked>());
      for (var i = 0; i < 100 && hub.connector!.outboxLength > 0; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(hub.connector!.outboxLength, 0);
      expect(secrets.m.containsKey(kZeconnectConnectorKey), isFalse);
      // Every poll notifies when it ends; the connector polls every 2 s.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      var polls = 0;
      void count() => polls++;
      hub.addListener(count);
      await Future<void>.delayed(const Duration(milliseconds: 4500));
      hub.removeListener(count);
      expect(polls, 0, reason: 'nothing is left to poll for');
    }

    test('reaches the app after a restart', () async {
      c.dispose();
      network.offline = false;
      (c, hub) = open(secrets, httpClient: network.client);
      await hub.openForRequests();
      expect(hub.connector!.phase, WalletPhase.idle);
      expect(hub.connector!.outboxLength, 1);
      await expectSentThenQuiet();
    });

    test('reaches the app without a restart', () async {
      network.offline = false;
      await expectSentThenQuiet();
      // A pairing made after polling ended is polled again.
      final next = _App(server!.route);
      expect(await hub.pair(await next.offer()), isA<Done<String>>());
      for (var i = 0; i < 100 && !await next.acceptMsg1(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      for (var i = 0; i < 200 && hub.connector!.phase != WalletPhase.confirming; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(hub.connector!.phase, WalletPhase.confirming);
      next.mailbox.close();
    });

    test('waits while the wallet is locked', () async {
      hub.pause();
      await Future<void>.delayed(const Duration(milliseconds: 200));
      network.offline = false;
      network.requests = 0;
      await Future<void>.delayed(const Duration(milliseconds: 4500));
      expect(network.requests, 0);
      expect(hub.connector!.outboxLength, 1);
      await hub.openForRequests();
      await expectSentThenQuiet();
    });
  },
      skip: zc.isEmpty ? 'needs --dart-define=ZC=<zeconnect checkout>' : null);

  test('with nothing stored, opening polls nothing', () async {
    final network = _Network();
    final (c, hub) = open(_Secrets(), httpClient: network.client);
    await hub.openForRequests();
    expect(hub.connector, isNotNull);
    var polls = 0;
    hub.addListener(() => polls++);
    await Future<void>.delayed(const Duration(milliseconds: 2500));
    expect((polls, network.requests), (0, 0));
    c.dispose();
  }, skip: zc.isEmpty ? 'needs --dart-define=ZC=<zeconnect checkout>' : null);

  test('pairs, records answers, and a restart answers what was decided', () async {
    final secrets = _Secrets();
    final app = _App(server!.route);
    var (c, hub) = open(secrets);
    expect(await hub.pair(await app.offer()), isA<Done<String>>());
    for (var i = 0; i < 100 && !await app.acceptMsg1(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    await pollUntil(hub, () => hub.connector!.phase == WalletPhase.confirming);
    expect(secrets.m.containsKey(kZeconnectConnectorKey), isFalse);
    expect(await hub.confirm('acct-1'), isA<Done<void>>());
    expect(secrets.m[kZeconnectAccountKey], 'acct-1');
    expect(secrets.m.containsKey(kZeconnectConnectorKey), isTrue);

    // R1: signing started, then the process died.
    final r1 = await app.request();
    await pollUntil(hub, () => hub.connector!.requests.length == 1);
    await leaveSigning(hub, hub.connector!.requests.single);
    // R3: a broadcast recorded, then the process died before sending it.
    final r3 = await app.request();
    // R4: received, nothing decided.
    final r4 = await app.request();
    await pollUntil(hub, () => hub.connector!.requests.length == 3);
    await hub.records.put(r3, RequestRecord(RecordState.broadcast, txid: explorer));
    c.dispose();

    (c, hub) = open(secrets);
    await hub.ensureOpen();
    expect(hub.accountUuid, 'acct-1');
    final got = <String, ffi.PaymentResult>{};
    for (var i = 0; i < 2; i++) {
      final ev = await app.next();
      final res = (ev! as ffi.EventPaymentResult).result;
      got[_hex(res.requestId)] = res;
    }
    expect(got[_hex(r1)]!.status, ffi.ResultStatus.builtUnsent);
    expect(got[_hex(r1)]!.txid.every((b) => b == 0), isTrue);
    expect(got[_hex(r3)]!.status, ffi.ResultStatus.broadcast);
    expect(_hex(got[_hex(r3)]!.txid), explorer);
    // R4 had no record: still waiting for the person.
    expect(hub.connector!.requests.map((r) => r.requestIdHex), [_hex(r4)]);

    // R4 declined: recorded, then sent; a status query reads the record.
    await hub.answer(r4, const Declined());
    final dec = (await app.next())! as ffi.EventPaymentResult;
    expect(dec.result.status, ffi.ResultStatus.declined);
    for (final (id, want) in [(r4, RequestState.declined), (r1, RequestState.builtUnsent)]) {
      final q = app.session.queryRequestStatus(ffi.RequestId(requestId: id));
      await app.put(q.outgoing.id, q.outgoing.frame);
      ffi.Event? st;
      for (var i = 0; i < 50 && st == null; i++) {
        await hub.connector!.poll();
        st = await app.next(tries: 2);
      }
      expect((st! as ffi.EventRequestStatus).answer.state, want);
    }
    c.dispose();
    app.mailbox.close();
  }, timeout: const Timeout(Duration(minutes: 2)),
      skip: zc.isEmpty ? 'needs --dart-define=ZC=<zeconnect checkout>' : null);
}
