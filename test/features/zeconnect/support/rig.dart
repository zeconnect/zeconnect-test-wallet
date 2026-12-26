// A paired hub over the real zeconnect core and a real mailbox, with the
// package's TestApp as the app.
import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:zcash_wallet/src/core/config/rpc_endpoint_config.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_hub.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_store.dart';
import 'package:zcash_wallet/src/providers/rpc_endpoint_provider.dart';
import 'package:zeconnect_wallet/src/ffi/zeconnect_ffi.dart' show MailboxRoute;
import 'package:zeconnect_wallet/testing.dart';
import 'package:zeconnect_wallet/zeconnect_wallet.dart';

import '../../../support/direct_mailbox_client.dart';
import 'signing.dart';
import 'swap_fakes.dart';

// Mainnet address (zeconnect ffi `fixture_addresses`, mainOrchardUa2).
const orchardPayee =
    'u1xsr8tnx5d2ayfzgp09e0x9tt3cyepx3yzsx4nrvv0wezkj4puc9g88pfhq2tswlu779spkwke8vzja6ymgafpqe20uwd7fn8dyvq2hpp';

const swapDeposit = SwapDeposit(
  provider: 'near-intents',
  depositAddress: depositAddress,
  reference: 'corr-1',
  quoted: '60',
);

int unixNow() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

/// Stored secrets that refuse every read, write and delete of the keys in
/// [refused], and run [onRead] and [onWrite] before each read and write.
class RigSecrets extends TestSecrets {
  final refused = <String>{};
  Future<void> Function(String key)? onRead;
  Future<void> Function(String key, String value)? onWrite;
  bool refusesDelete = false;

  @override
  Future<String?> read(String key) async {
    if (refused.contains(key)) throw StateError('refused');
    await onRead?.call(key);
    return super.read(key);
  }

  @override
  Future<void> write(String key, String value) async {
    if (refused.contains(key)) throw StateError('refused');
    await onWrite?.call(key, value);
    await super.write(key, value);
  }

  @override
  Future<void> delete(String key) async {
    if (refusesDelete || refused.contains(key)) throw StateError('refused');
    await super.delete(key);
  }
}

/// The hub's client over a network whose next [failures] requests fail.
class RigNetwork {
  int failures = 0;

  /// Requests sent so far.
  int requests = 0;
  http.Client client() => _RigClient(this, directMailboxClient());
}

class _RigClient extends http.BaseClient {
  _RigClient(this._network, this._inner);
  final RigNetwork _network;
  final http.Client _inner;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    _network.requests++;
    if (_network.failures > 0) {
      _network.failures--;
      throw http.ClientException('offline', request.url);
    }
    return _inner.send(request);
  }

  @override
  void close() => _inner.close();
}

class _Rpc extends RpcEndpointNotifier {
  _Rpc(this._name);
  final String _name;
  @override
  RpcEndpointConfig build() => RpcEndpointConfig(networkName: _name, lightwalletdUrl: 'https://rpc.example:443');
}

class Rig {
  Rig._(this.app, this.networkName, this.overrides);
  final TestApp app;

  /// Vizor's network, and what else of the wallet a screen reads.
  final String networkName;
  final List<Override> overrides;
  final secrets = RigSecrets();
  final network = RigNetwork();
  final ledger = FakeLedger();
  late ProviderContainer container;
  late ZeconnectHub hub;

  static Future<Rig> paired(
    MailboxRoute route, {
    // Swaps are declared on mainnet only (vizorHello).
    String networkName = 'main',
    List<Override> overrides = const [],
  }) async {
    final rig = Rig._(TestApp(route, unixNow), networkName, overrides);
    addTearDown(rig.app.close);
    rig._open();
    expect(await rig.hub.pair(await rig.app.offer()), isA<Done<String>>());
    for (var i = 0; i < 100 && !await rig.app.acceptMsg1(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    await rig.pollUntil(() => rig.hub.connector!.phase == WalletPhase.confirming);
    expect(await rig.hub.confirm('acct-1'), isA<Done<void>>());
    return rig;
  }

  void _open() {
    container = ProviderContainer(overrides: [
      rpcEndpointProvider.overrideWith(() => _Rpc(networkName)),
      zeconnectHubProvider.overrideWith((ref) {
        final hub = ZeconnectHub(ref, secrets: secrets, httpClient: network.client, ledger: ledger);
        ref.onDispose(hub.dispose);
        return hub;
      }),
      ...overrides,
    ]);
    addTearDown(container.dispose);
    hub = container.read(zeconnectHubProvider);
  }

  /// The process dies and Vizor starts again, over what it saved, changed by
  /// [edit].
  Future<void> restart({void Function(Map<String, dynamic> saved)? edit, bool open = true}) async {
    container.dispose();
    if (edit != null) {
      final saved =
          jsonDecode(utf8.decode(base64Decode(secrets.m[kZeconnectConnectorKey]!))) as Map<String, dynamic>;
      edit(saved);
      secrets.m[kZeconnectConnectorKey] = base64Encode(utf8.encode(jsonEncode(saved)));
    }
    _open();
    if (open) await hub.ensureOpen();
  }

  Future<void> pollUntil(FutureOr<bool> Function() done) async {
    for (var i = 0; i < 1500; i++) {
      if (await done()) return;
      await hub.connector!.poll();
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    fail('not reached');
  }

  /// A request of either kind, received: [swap] a swap, else a payment.
  Future<PendingRequest> receive({required bool swap, int zat = 100000, int? expires}) async {
    final at = expires ?? app.expiresIn(3600);
    final id = hexOf(swap
        ? await app.requestSwap(usdcBase.copyWith(expires: at))
        : await app.request([PaymentSpec(address: orchardPayee, amountZat: zat, label: 'Asha')], expires: at));
    await pollUntil(() => hub.holds(id));
    return [...hub.connector!.requests, ...hub.connector!.swapRequests].firstWhere((r) => r.requestIdHex == id);
  }

  Future<RecordOf> record(PendingRequest r) async => (await hub.records.load())[r.requestId];

  /// The app's next result: its status, reason, txid and deposit address.
  Future<Result> result() async {
    for (var i = 0; i < 60; i++) {
      switch (await app.nextEvent(tries: 1)) {
        case EventPaymentResult(:final result):
          return (result.status, result.reason, hexOf(result.txid), '', '', hexOf(result.requestId));
        case EventSwapPaymentResult(:final result):
          return (
            result.status,
            result.reason,
            hexOf(result.txid),
            result.depositAddress,
            result.quoted,
            hexOf(result.requestId),
          );
        case null:
          await hub.connector?.poll();
        case final other:
          fail('unexpected $other');
      }
    }
    fail('no result');
  }

  /// What the wallet answers a query about [r].
  Future<RequestStatusAnswer> status(PendingRequest r) async {
    await app.queryRequest(r.requestId);
    for (var i = 0; i < 60; i++) {
      await hub.connector!.poll();
      if (await app.nextEvent(tries: 1) case final EventRequestStatus e) return e.answer;
    }
    fail('no status');
  }
}

typedef RecordOf = RequestRecord?;
typedef Result = (ResultStatus, String, String, String, String, String);
