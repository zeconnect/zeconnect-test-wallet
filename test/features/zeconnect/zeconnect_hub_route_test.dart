// The hub's connector as the app builds it: its mailbox traffic takes the
// wallet's network route, read from the Rust bridge.
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_hub.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_store.dart';
import 'package:zcash_wallet/src/rust/api/network_privacy.dart' as rust;
import 'package:zcash_wallet/src/rust/frb_generated.dart';
import 'package:zcash_wallet/src/rust/network_privacy.dart' as rust_types;
import 'package:zeconnect_wallet/src/ffi/zeconnect_ffi.dart' show MailboxRoute;
import 'package:zeconnect_wallet/src/state.dart' show StoredFrame, WalletState;
import 'package:zeconnect_wallet/zeconnect_wallet.dart';

void main() {
  final api = _Rust();
  setUpAll(() => RustLib.initMock(api: api));
  tearDownAll(RustLib.dispose);
  setUp(api.torUrls.clear);

  /// Polls a connector holding one frame to send, whose relay is a local
  /// server; returns the relay's URL and the requests that reached it.
  Future<(Uri, List<String>)> pollOnce() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final direct = <String>[];
    server.listen((req) async {
      direct.add('${req.method} ${req.uri.path}');
      // Ends the exchange before an answer the zeconnect core would read.
      (await req.response.detachSocket(writeHeaders: false)).destroy();
    });
    final relay = Uri.parse('http://127.0.0.1:${server.port}/relay');
    const directory = 'https://mailbox.example';
    final secrets = _Secrets();
    await VizorConnectorStore(secrets).write(
      WalletState(
        routes: [
          MailboxRoute(relay: directory, ohttpRelay: '$relay', keysHash: Uint8List(32)),
        ],
        outbox: [StoredFrame(directory, Uint8List(16), Uint8List(4096))],
      ).encode(),
    );
    final provider = Provider<ZeconnectHub>((ref) {
      final hub = ZeconnectHub(ref, secrets: secrets);
      ref.onDispose(hub.dispose);
      return hub;
    });
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final c = container.read(provider).newConnector(Network.test);
    addTearDown(c.dispose);
    expect(await c.open(), isA<Done<void>>());
    expect(await c.poll(), isA<Deferred<void>>());
    expect(c.outboxLength, 1);
    return (relay, direct);
  }

  test('with Tor on, mailbox traffic goes to the Tor bridge and nothing goes direct', () async {
    api.tor = true;
    final (relay, direct) = await pollOnce();
    expect(api.torUrls, ['$relay']);
    expect(direct, isEmpty);
  });

  test('with Tor off, mailbox traffic goes direct', () async {
    api.tor = false;
    final (_, direct) = await pollOnce();
    expect(direct, ['GET /relay']);
    expect(api.torUrls, isEmpty);
  });
}

/// The Rust API's route setting and its Tor GET, which fails.
class _Rust implements RustLibApi {
  bool tor = false;
  final torUrls = <String>[];

  @override
  bool crateApiNetworkPrivacyIsTorEnabled() => tor;

  @override
  rust_types.NetworkPrivacyStatus crateApiNetworkPrivacyGetNetworkPrivacyStatus() =>
      tor ? rust_types.NetworkPrivacyStatus.ready : rust_types.NetworkPrivacyStatus.direct;

  @override
  BigInt crateApiNetworkPrivacyTorHttpBeginRequest() => BigInt.one;

  @override
  void crateApiNetworkPrivacyTorHttpCancelRequest({required BigInt requestId}) {}

  @override
  Future<rust.NetworkHttpResponse> crateApiNetworkPrivacyTorHttpGet({
    required String url,
    required List<rust.NetworkHttpHeader> headers,
    BigInt? timeoutMilliseconds,
    BigInt? requestId,
    BigInt? maxBodyBytes,
  }) async {
    torUrls.add(url);
    throw 'Tor HTTP connection could not be opened'; // ignore: only_throw_errors
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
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
