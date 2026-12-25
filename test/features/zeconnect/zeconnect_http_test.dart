import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:zcash_wallet/src/core/network/network_http_client.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_http.dart';
import 'package:zcash_wallet/src/rust/api/network_privacy.dart' as rust;
import 'package:zcash_wallet/src/rust/frb_generated.dart';
import 'package:zeconnect_wallet/src/mailbox.dart'
    show encapsulatedAnswerLen, maxKeysLen;

void main() {
  ZeconnectNetworkClient onTor(
    TorHttpBridge bridge, [
    Duration timeout = zeconnectRequestTimeout,
  ]) => ZeconnectNetworkClient(
    NetworkHttpClient(
      torDesired: () => true,
      torBootstrapping: () => false,
      torBridge: bridge,
    ),
    timeout,
  );

  ZeconnectNetworkClient direct([Duration timeout = zeconnectRequestTimeout]) =>
      ZeconnectNetworkClient(
        NetworkHttpClient(
          directClient: zeconnectDirectClient(timeout),
          torDesired: () => false,
          torBootstrapping: () => false,
          torBridge: _Bridge(const []),
        ),
        timeout,
      );

  final relay = Uri.parse('https://relay.example/ohttp');

  test('with Tor on, a relay POST goes through the Tor bridge unchanged '
      'and its answer comes back', () async {
    final bridge = _Bridge([
      NetworkHttpResponse(
        statusCode: 200,
        bodyBytes: Uint8List.fromList([9, 8, 7]),
        headers: const {
          'content-type': ['message/ohttp-res'],
        },
      ),
    ]);
    final c = onTor(bridge);
    addTearDown(c.close);
    final body = Uint8List.fromList(List.generate(300, (i) => i % 256));
    final r = await http.Response.fromStream(
      await c.send(
        http.Request('POST', Uri.parse('https://relay.example/ohttp'))
          ..headers['Content-Type'] = 'message/ohttp-req'
          ..bodyBytes = body,
      ),
    );
    expect(bridge.seen.single.method, 'POST');
    expect(bridge.seen.single.body, body);
    expect(bridge.seen.single.headers['Content-Type'], 'message/ohttp-req');
    expect(r.statusCode, 200);
    expect(r.bodyBytes, [9, 8, 7]);
    expect(r.headers['content-type'], 'message/ohttp-res');
  });

  test(
    'with Tor on, the gateway key GET goes through the Tor bridge',
    () async {
      final bridge = _Bridge([
        NetworkHttpResponse(statusCode: 200, bodyBytes: utf8.encode('keys')),
      ]);
      final c = onTor(bridge);
      addTearDown(c.close);
      // The package sends it to the relay, never to the directory.
      final r = await c.get(Uri.parse('https://relay.example/ohttp'));
      expect(bridge.seen.single.method, 'GET');
      expect(bridge.seen.single.uri, Uri.parse('https://relay.example/ohttp'));
      expect(r.body, 'keys');
    },
  );

  for (final method in ['GET', 'POST']) {
    test(
      'with Tor on, a redirect of a $method is returned, not followed',
      () async {
        final bridge = _Bridge([
          NetworkHttpResponse(
            statusCode: 307,
            bodyBytes: Uint8List(0),
            headers: const {
              'location': ['https://elsewhere.example/'],
            },
          ),
          NetworkHttpResponse(statusCode: 200, bodyBytes: Uint8List(0)),
        ]);
        final c = onTor(bridge);
        addTearDown(c.close);
        final r = await c.send(
          http.Request(method, Uri.parse('https://relay.example/ohttp')),
        );
        expect(r.statusCode, 307);
        expect(bridge.seen, hasLength(1));
      },
    );

    for (final status in [302, 303, 307]) {
      test(
        'with Tor off, a $status redirect of a $method is returned, not followed',
        () async {
          final got = <String>[];
          final server = await _serve((req) async {
            got.add(req.uri.path);
            req.response.statusCode = req.uri.path == '/ohttp' ? status : 200;
            req.response.headers.set('location', '/elsewhere');
            await req.response.close();
          });
          final c = direct();
          addTearDown(c.close);
          final r = await c.send(http.Request(method, server));
          expect(r.statusCode, status);
          expect(got, ['/ohttp']);
        },
      );
    }
  }

  test('a method the Tor route cannot carry fails as an exception, '
      'which the mailbox reads as unreachable', () async {
    final c = onTor(_Bridge(const []));
    addTearDown(c.close);
    await expectLater(
      c.delete(Uri.parse('https://relay.example/ohttp')),
      throwsA(isA<http.ClientException>()),
    );
  });

  test('with Tor off, requests go direct', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final got = <String>[];
    server.listen((req) async {
      got.add('${req.method} ${await utf8.decodeStream(req)}');
      req.response.statusCode = 200;
      req.response.write('direct');
      await req.response.close();
    });
    final bridge = _Bridge(const []);
    final c = ZeconnectNetworkClient(
      NetworkHttpClient(
        torDesired: () => false,
        torBootstrapping: () => false,
        torBridge: bridge,
      ),
    );
    addTearDown(c.close);
    final r = await c.post(
      Uri.parse('http://127.0.0.1:${server.port}/ohttp'),
      body: 'frame',
    );
    expect(r.body, 'direct');
    expect(got, ['POST frame']);
    expect(bridge.seen, isEmpty);
  });

  group('failures the mailbox reads as a lost answer', () {
    final api = _FailingRust();
    setUpAll(() => RustLib.initMock(api: api));
    tearDownAll(RustLib.dispose);

    for (final method in ['GET', 'POST']) {
      for (final (error, matcher) in [
        (
          'HTTP-over-Tor error: Hyper error: connection closed',
          isA<http.ClientException>(),
        ),
        (
          'Tor HTTP connection could not be opened: exit',
          isA<http.ClientException>(),
        ),
        ('HTTP response exceeds byte limit', isA<http.ClientException>()),
        ('Tor HTTP request timed out after 15000 ms', isA<TimeoutException>()),
      ]) {
        test(
          'with Tor on, a $method the Rust bridge ends with "$error"',
          () async {
            api.error = error;
            final c = onTor(const RustTorHttpBridge());
            addTearDown(c.close);
            await expectLater(
              c.send(http.Request(method, relay)),
              throwsA(matcher),
            );
          },
        );
      }

      test('with Tor off, a $method nothing listens for', () async {
        final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final port = s.port;
        await s.close();
        final c = direct();
        addTearDown(c.close);
        await expectLater(
          c.send(
            http.Request(method, Uri.parse('http://127.0.0.1:$port/ohttp')),
          ),
          throwsA(isA<http.ClientException>()),
        );
      });
    }

    test('with Tor off, the default client bounds the TLS handshakes a relay '
        'leaves unanswered, for that relay only', () async {
      final relay = await _RawRelay.start();
      addTearDown(relay.stop);
      final c = ZeconnectNetworkClient(null, const Duration(milliseconds: 200));
      addTearDown(c.close);
      Future<void> ask(Matcher error) => expectLater(
        c.send(http.Request('GET', relay.uri(scheme: 'https'))),
        throwsA(error),
      );
      for (var k = 0; k < zeconnectMaxOpening / 8; k++) {
        await Future.wait([
          for (var i = 0; i < 8; i++) ask(isA<TimeoutException>()),
        ]);
      }
      expect(relay.accepted, zeconnectMaxOpening);
      for (var i = 0; i < 8; i++) {
        await ask(isA<http.ClientException>());
      }
      expect(relay.accepted, zeconnectMaxOpening);

      final other = await _serve((req) async {
        req.response.write('other');
        await req.response.close();
      });
      expect((await c.get(other)).body, 'other');

      // Once the relay closes them, it is asked again.
      relay.drop();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await ask(isA<TimeoutException>());
      expect(relay.accepted, zeconnectMaxOpening + 1);
    });

    test('the default client keeps its bound on opening connections after '
        'Tor is switched on and off', () async {
      final relay = await _RawRelay.start();
      addTearDown(relay.stop);
      final c = ZeconnectNetworkClient(null, const Duration(milliseconds: 200));
      addTearDown(c.close);
      addTearDown(NetworkHttpClient.allowDirectRequests);
      await NetworkHttpClient.quiesceDirectRequests();
      await expectLater(
        c.send(http.Request('GET', relay.uri(scheme: 'https'))),
        throwsA(isA<http.ClientException>()),
      );
      expect(relay.accepted, 0);
      NetworkHttpClient.allowDirectRequests();
      for (var i = 0; i < zeconnectMaxOpening + 4; i++) {
        await expectLater(
          c.send(http.Request('GET', relay.uri(scheme: 'https'))),
          throwsA(anyOf(isA<TimeoutException>(), isA<http.ClientException>())),
        );
      }
      expect(relay.accepted, zeconnectMaxOpening);
    });
  });

  group('an answer is bounded while it is received', () {
    test('the bound is the longest answer the package reads', () {
      expect(zeconnectMaxAnswerBytes, maxKeysLen);
      expect(
        zeconnectMaxAnswerBytes,
        greaterThanOrEqualTo(encapsulatedAnswerLen),
      );
    });

    for (final method in ['GET', 'POST']) {
      test('with Tor on, a $method carries the bound to the bridge', () async {
        NetworkHttpResponse answer(int n) =>
            NetworkHttpResponse(statusCode: 200, bodyBytes: Uint8List(n));
        final bridge = _Bridge([
          answer(zeconnectMaxAnswerBytes),
          answer(zeconnectMaxAnswerBytes + 1),
        ]);
        final c = onTor(bridge);
        addTearDown(c.close);
        final r = await c.send(http.Request(method, relay));
        expect(await r.stream.toBytes(), hasLength(zeconnectMaxAnswerBytes));
        await expectLater(
          c.send(http.Request(method, relay)),
          throwsA(isA<http.ClientException>()),
        );
        expect(bridge.seen.map((s) => s.maxBodyBytes), [
          zeconnectMaxAnswerBytes,
          zeconnectMaxAnswerBytes,
        ]);
      });

      test(
        'with Tor off, a $method answer of the bound is read and one byte more is refused',
        () async {
          final server = await _serve((req) async {
            await req.drain<void>();
            req.response.add(Uint8List(int.parse(req.uri.query)));
            await req.response.close();
          });
          final c = direct();
          addTearDown(c.close);
          Future<http.StreamedResponse> ask(int n) =>
              c.send(http.Request(method, server.replace(query: '$n')));
          expect(
            await (await ask(zeconnectMaxAnswerBytes)).stream.toBytes(),
            hasLength(zeconnectMaxAnswerBytes),
          );
          await expectLater(
            ask(zeconnectMaxAnswerBytes + 1),
            throwsA(isA<http.ClientException>()),
          );
        },
      );
    }

    test(
      'with Tor off, an endless answer is cut and its connection closed',
      () async {
        final relay = await _RawRelay.start(endless: true);
        addTearDown(relay.stop);
        final c = direct();
        addTearDown(c.close);
        await expectLater(
          c.send(http.Request('GET', relay.uri())),
          throwsA(isA<http.ClientException>()),
        );
        await relay.expectOpen(0);
        expect(relay.accepted, 1);
      },
    );
  });

  group('a request given up on is ended', () {
    const short = Duration(milliseconds: 200);

    test('with Tor off, timed-out requests leave no connection open', () async {
      final relay = await _RawRelay.start();
      addTearDown(relay.stop);
      final c = direct(short);
      addTearDown(c.close);
      for (var k = 0; k < 5; k++) {
        await Future.wait([
          for (var i = 0; i < 8; i++)
            expectLater(
              c.send(http.Request(i.isEven ? 'GET' : 'POST', relay.uri())),
              throwsA(isA<TimeoutException>()),
            ),
        ]);
      }
      expect(relay.accepted, 40);
      await relay.expectOpen(0);
    });

    test('with Tor off, a connection stops opening at the timeout', () {
      expect(zeconnectDirectClient(short).connectionTimeout, short);
    });

    for (final scheme in ['http', 'https']) {
      test('with Tor off, close ends an $scheme request in flight', () async {
        final relay = await _RawRelay.start();
        addTearDown(relay.stop);
        final c = direct();
        final ended = expectLater(
          c.send(http.Request('POST', relay.uri(scheme: scheme))),
          throwsA(isA<http.ClientException>()),
        );
        await relay.expectOpen(1);
        c.close();
        await ended;
        // An unanswered TLS handshake is left to the relay to close.
        if (scheme == 'http') await relay.expectOpen(0);
        await expectLater(
          c.send(http.Request('GET', relay.uri())),
          throwsA(isA<http.ClientException>()),
        );
        expect(relay.accepted, 1);
      });
    }

    test('with Tor off, a slow answer inside the timeout is read', () async {
      final server = await _serve((req) async {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        req.response.write('late');
        await req.response.close();
      });
      final c = direct(const Duration(seconds: 5));
      addTearDown(c.close);
      expect((await c.get(server)).body, 'late');
    });

    for (final method in ['GET', 'POST']) {
      test(
        'with Tor on, a $method past the timeout is cancelled at the bridge, once',
        () async {
          final bridge = _StalledBridge();
          final c = onTor(bridge, short);
          addTearDown(c.close);
          await expectLater(
            c.send(http.Request(method, relay)),
            throwsA(isA<TimeoutException>()),
          );
          expect((bridge.started, bridge.cancelled), (1, 1));
          expect(bridge.timeout, isNotNull);
        },
      );

      test('with Tor on, close cancels a $method at the bridge', () async {
        final bridge = _StalledBridge();
        final c = onTor(bridge);
        final ended = expectLater(
          c.send(http.Request(method, relay)),
          throwsA(isA<http.ClientException>()),
        );
        await Future<void>.delayed(Duration.zero);
        expect((bridge.started, bridge.cancelled), (1, 0));
        c.close();
        await ended;
        expect(bridge.cancelled, 1);
        await expectLater(
          c.send(http.Request(method, relay)),
          throwsA(isA<http.ClientException>()),
        );
        expect(bridge.started, 1);
      });
    }
  });
}

/// The `/ohttp` URL of a local HTTP server answering with [answer].
Future<Uri> _serve(Future<void> Function(HttpRequest) answer) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  server.listen(answer);
  return Uri.parse('http://127.0.0.1:${server.port}/ohttp');
}

/// A relay that accepts connections and never answers, or with [endless]
/// answers with a body that does not end. Counts its connections.
class _RawRelay {
  _RawRelay._(this._server);
  final ServerSocket _server;
  final _sockets = <Socket>{};
  int accepted = 0;

  static Future<_RawRelay> start({bool endless = false}) async {
    final r = _RawRelay._(
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
    );
    r._server.listen((s) {
      r.accepted++;
      r._sockets.add(s);
      void gone() {
        if (r._sockets.remove(s)) s.destroy();
      }

      s.done.then((_) => gone(), onError: (_) => gone());
      s.listen((_) {}, onDone: gone, onError: (_) => gone());
      if (endless) unawaited(r._pour(s));
    });
    return r;
  }

  Future<void> _pour(Socket s) async {
    s.write('HTTP/1.1 200 OK\r\n\r\n');
    try {
      while (_sockets.contains(s)) {
        s.add(Uint8List(1024));
        await s.flush();
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
    } on Object {
      if (_sockets.remove(s)) s.destroy();
    }
  }

  Uri uri({String scheme = 'http'}) =>
      Uri.parse('$scheme://127.0.0.1:${_server.port}/ohttp');

  /// Waits up to two seconds for [n] connections to be open.
  Future<void> expectOpen(int n) async {
    for (var i = 0; i < 200 && _sockets.length != n; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(_sockets, hasLength(n));
  }

  /// Closes every open connection.
  void drop() {
    for (final s in _sockets.toList()) {
      s.destroy();
    }
    _sockets.clear();
  }

  Future<void> stop() async {
    drop();
    await _server.close();
  }
}

/// The Rust API failing every Tor request with [error], a String as the
/// generated bindings decode it.
class _FailingRust implements RustLibApi {
  String error = '';

  @override
  bool crateApiNetworkPrivacyIsTorEnabled() => false;

  @override
  BigInt crateApiNetworkPrivacyTorHttpBeginRequest() => BigInt.one;

  @override
  void crateApiNetworkPrivacyTorHttpCancelRequest({
    required BigInt requestId,
  }) {}

  @override
  Future<rust.NetworkHttpResponse> crateApiNetworkPrivacyTorHttpGet({
    required String url,
    required List<rust.NetworkHttpHeader> headers,
    BigInt? timeoutMilliseconds,
    BigInt? requestId,
    BigInt? maxBodyBytes,
  }) async => throw error;

  @override
  Future<rust.NetworkHttpResponse> crateApiNetworkPrivacyTorHttpPost({
    required String url,
    required List<rust.NetworkHttpHeader> headers,
    required List<int> body,
    BigInt? timeoutMilliseconds,
    BigInt? requestId,
    BigInt? maxBodyBytes,
  }) async => throw error;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A Tor bridge whose requests end only when they are cancelled, with the
/// String the Rust bridge gives.
class _StalledBridge implements TorHttpBridge {
  int started = 0;
  int cancelled = 0;
  Duration? timeout;

  Future<NetworkHttpResponse> _stall(
    Duration? timeout,
    Future<void>? cancelSignal,
  ) async {
    started++;
    this.timeout = timeout;
    await (cancelSignal ?? Completer<void>().future);
    cancelled++;
    throw 'Tor HTTP request cancelled'; // ignore: only_throw_errors
  }

  @override
  Future<NetworkHttpResponse> get(
    Uri uri, {
    required Map<String, String> headers,
    required Duration? timeout,
    Future<void>? cancelSignal,
    int? maxBodyBytes,
  }) => _stall(timeout, cancelSignal);

  @override
  Future<NetworkHttpResponse> post(
    Uri uri, {
    required Map<String, String> headers,
    required List<int> bodyBytes,
    required Duration? timeout,
    Future<void>? cancelSignal,
    int? maxBodyBytes,
  }) => _stall(timeout, cancelSignal);

  @override
  Future<NetworkHttpResponse> download(
    Uri uri, {
    required Map<String, String> headers,
    required String destinationPath,
  }) => throw UnimplementedError();
}

class _Seen {
  _Seen(this.method, this.uri, this.headers, this.body, this.maxBodyBytes);
  final String method;
  final Uri uri;
  final Map<String, String> headers;
  final List<int> body;
  final int? maxBodyBytes;
}

/// Vizor's Tor bridge boundary (TorHttpBridge), answering from a list. A
/// body over the caller's budget is refused as the Rust bridge refuses it.
class _Bridge implements TorHttpBridge {
  _Bridge(this.answers);
  final List<NetworkHttpResponse> answers;
  final seen = <_Seen>[];

  NetworkHttpResponse _next(
    String method,
    Uri uri,
    Map<String, String> headers,
    List<int> body,
    int? maxBodyBytes,
  ) {
    seen.add(_Seen(method, uri, Map.of(headers), List.of(body), maxBodyBytes));
    final answer = answers[seen.length - 1];
    if (maxBodyBytes != null && answer.bodyBytes.length > maxBodyBytes) {
      throw 'HTTP response exceeds byte limit'; // ignore: only_throw_errors
    }
    return answer;
  }

  @override
  Future<NetworkHttpResponse> get(
    Uri uri, {
    required Map<String, String> headers,
    required Duration? timeout,
    Future<void>? cancelSignal,
    int? maxBodyBytes,
  }) async => _next('GET', uri, headers, const [], maxBodyBytes);

  @override
  Future<NetworkHttpResponse> post(
    Uri uri, {
    required Map<String, String> headers,
    required List<int> bodyBytes,
    required Duration? timeout,
    Future<void>? cancelSignal,
    int? maxBodyBytes,
  }) async => _next('POST', uri, headers, bodyBytes, maxBodyBytes);

  @override
  Future<NetworkHttpResponse> download(
    Uri uri, {
    required Map<String, String> headers,
    required String destinationPath,
  }) => throw UnimplementedError();
}
