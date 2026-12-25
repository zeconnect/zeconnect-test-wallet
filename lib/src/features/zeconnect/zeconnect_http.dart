// zeconnect's mailbox traffic on the wallet's own network route.
//
// WalletConnector reaches the mailbox through an `http.Client`. This client
// sends each request through [NetworkHttpClient], so the requests follow the
// route the person chose for the rest of the wallet: Tor when it is on,
// direct otherwise. zeconnect sends only POSTs to its Oblivious HTTP relay and
// one GET for the gateway's keys, both of which the Tor route carries.
library;

import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../../core/network/network_http_client.dart';

/// Largest answer read: a gateway key configuration (`maxKeysLen`,
/// zeconnect_wallet lib/src/mailbox.dart). An encapsulated answer is shorter.
const zeconnectMaxAnswerBytes = 8192;

/// How long one request may take, route setup and body included. The package
/// stops waiting for an answer after the same time.
const zeconnectRequestTimeout = Duration(seconds: 15);

/// Most connections to one host and port that may be opening at a time: twice
/// the requests the package has out at once.
const zeconnectMaxOpening = 16;

/// The [HttpClient] of the direct route. Aborting a request does not end a
/// connection still opening; [timeout] does.
///
/// dart:io has no way to end a TLS handshake the peer leaves unanswered: that
/// socket stays until the peer closes it. No more than [zeconnectMaxOpening]
/// are held for one host and port, and connecting there fails while they are.
HttpClient zeconnectDirectClient(Duration timeout) {
  final opening = <String, int>{};
  return HttpClient()
    ..connectionTimeout = timeout
    ..connectionFactory = (uri, proxyHost, proxyPort) async {
      final host = proxyHost ?? uri.host;
      final port = proxyPort ?? uri.port;
      final key = '$host:$port';
      if ((opening[key] ?? 0) >= zeconnectMaxOpening) {
        throw SocketException('too many connections opening to $key');
      }
      opening[key] = (opening[key] ?? 0) + 1;
      void opened() {
        final left = opening[key]! - 1;
        left == 0 ? opening.remove(key) : opening[key] = left;
      }

      final ConnectionTask<Socket> task;
      try {
        // HttpClient itself runs TLS through a proxy's tunnel.
        task = proxyHost == null && uri.isScheme('https')
            ? await SecureSocket.startConnect(host, port)
            : await Socket.startConnect(host, port);
      } catch (_) {
        opened();
        rethrow;
      }
      unawaited(
        task.socket.then((_) => opened(), onError: (Object _) => opened()),
      );
      return ConnectionTask.fromSocket(task.socket, () {
        // A handshake answered after this leaves no socket behind.
        task.socket.then((s) => s.destroy(), onError: (Object _) {}).ignore();
        task.cancel();
      });
    };
}

/// Every failure to get an answer is an [http.ClientException], or a
/// [TimeoutException] when [requestTimeout] passed: the mailbox reads both as
/// a lost answer.
class ZeconnectNetworkClient extends http.BaseClient {
  ZeconnectNetworkClient([
    NetworkHttpClient? network,
    this.requestTimeout = zeconnectRequestTimeout,
  ]) : _network =
           network ??
           NetworkHttpClient(
             newDirectClient: () => zeconnectDirectClient(requestTimeout),
           );

  final NetworkHttpClient _network;
  final Duration requestTimeout;

  /// The cancel signal of each request in flight.
  final Set<Completer<void>> _inFlight = {};
  bool _closed = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final body = await request.finalize().toBytes();
    if (_closed) throw _failure('the client is closed', request);
    final cancel = Completer<void>();
    _inFlight.add(cancel);
    var timedOut = false;
    // The network client's timeout leaves out the wait for a Tor bootstrap
    // and starts again when it retries a GET; this one covers both.
    final deadline = Timer(requestTimeout, () {
      timedOut = true;
      if (!cancel.isCompleted) cancel.complete();
    });
    try {
      // No redirects: an Oblivious HTTP request goes to the one relay the
      // offer names and nowhere else.
      final r = await _network.request(
        request.method,
        request.url,
        headers: request.headers,
        bodyBytes: body,
        timeout: requestTimeout,
        cancelSignal: cancel.future,
        maxBodyBytes: zeconnectMaxAnswerBytes,
        maxRedirects: 0,
      );
      return http.StreamedResponse(
        Stream.value(r.bodyBytes),
        r.statusCode,
        contentLength: r.bodyBytes.length,
        request: request,
        headers: {
          for (final e in r.headers.entries)
            if (e.value.isNotEmpty) e.key: e.value.join(', '),
        },
      );
    } on TimeoutException {
      rethrow;
    } catch (e, st) {
      // The Rust bridge throws its errors as a String.
      Error.throwWithStackTrace(
        timedOut
            ? TimeoutException('zeconnect request timed out', requestTimeout) // l10n-ignore: exception text
            : _failure('$e', request),
        st,
      );
    } finally {
      deadline.cancel();
      _inFlight.remove(cancel);
    }
  }

  static http.ClientException _failure(
    String message,
    http.BaseRequest request,
  ) => http.ClientException(message, request.url);

  /// Ends every request in flight and closes their connections.
  @override
  void close() {
    _closed = true;
    for (final cancel in _inFlight) {
      if (!cancel.isCompleted) cancel.complete();
    }
    _network.close(force: true);
  }
}
