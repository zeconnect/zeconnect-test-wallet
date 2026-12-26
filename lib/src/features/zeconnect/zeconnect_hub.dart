/// The one zeconnect pairing this wallet holds, and what it answers from
/// Vizor's own state.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:zeconnect_wallet/zeconnect_wallet.dart' hide txReports;

import '../../core/l10n/l10n.dart';
import '../../providers/rpc_endpoint_provider.dart';
import 'zeconnect_http.dart';
import 'zeconnect_ledger.dart';
import 'zeconnect_logic.dart';
import 'zeconnect_native.dart';
import 'zeconnect_regtest.dart';
import 'zeconnect_store.dart';

/// The network this wallet declares at pairing, or null when zeconnect has
/// no value for it: CONNECT §6.1 knows main and test only, so a regtest
/// wallet cannot pair (every regtest address would fail §6.2 rule 2).
Network? zeconnectNetwork(String vizorNetworkName) => switch (vizorNetworkName) {
  'main' => Network.main,
  'test' => Network.test,
  _ => null,
};

/// What Vizor declares (§6.1). `multiRecipient`: a request is paid by one
/// `propose_send_multi` transaction. `nu63`: Vizor builds v6 transactions
/// once NU6.3 is active, whose Orchard bundle is the Ironwood pool
/// (rust/src/wallet/sync/send.rs `proposed_tx_version_for_send`).
/// `swaps`: a swap payment request is paid through Vizor's NEAR Intents
/// 1Click adapter and its ZEC deposit sender (zeconnect_swap.dart), on
/// mainnet only (`isSwapFeatureEnabledForNetwork`).
/// `lifecycle`: requests end, pairings are confirmed to the app and doubts
/// are settled as §6.3, §6.4 and §6.7 say.
WalletHello vizorHello(Network network) => WalletHello(
  walletName: 'zeconnect test wallet', // l10n-ignore: product name sent to the app at pairing
  network: network,
  multiRecipient: true,
  nu63: true,
  queries: true,
  swaps: network == Network.main,
  // No cap beyond the protocol's: one propose_send_multi pays every payee.
  maxPayments: 0,
  // §2.2: declared only for a handed-over offer whose sender Vizor can
  // return to (pair's canReturn); otherwise the codes are compared.
  handoffReturn: true,
  lifecycle: true,
);

/// Why connecting apps cannot run on this wallet.
enum ZeconnectUnavailableKind {
  /// Built without `VIZOR_ZECONNECT`.
  notInBuild,

  /// The zeconnect native library is not loaded here.
  notOnDevice,

  /// The wallet's network is neither main nor test (§6.1).
  network,

  /// The saved pairing could not be read; [ZeconnectUnavailable.cause] says
  /// why.
  savedConnectionUnreadable,
}

/// The hub's state when connecting apps cannot run; the screen turns it into
/// text with [zeconnectUnavailableText].
@immutable
class ZeconnectUnavailable {
  const ZeconnectUnavailable(this.kind, [this.cause]);

  final ZeconnectUnavailableKind kind;

  /// The error behind [ZeconnectUnavailableKind.savedConnectionUnreadable];
  /// null for the other kinds.
  final Object? cause;
}

/// What the Connect an app screen says for [unavailable].
String zeconnectUnavailableText(
  AppLocalizations l10n,
  ZeconnectUnavailable unavailable,
) => switch (unavailable.kind) {
  ZeconnectUnavailableKind.notInBuild => l10n.zeconnectUnavailableBuild,
  ZeconnectUnavailableKind.notOnDevice => l10n.zeconnectUnavailableDevice,
  ZeconnectUnavailableKind.network => l10n.zeconnectUnavailableNetwork,
  ZeconnectUnavailableKind.savedConnectionUnreadable =>
    l10n.zeconnectUnavailableSavedConnection('${unavailable.cause}'),
};

/// How long an erase waits for the app to be told ([ZeconnectHub.endForErase]):
/// a few round trips over Tor, and the longest an erase without a network is
/// held up.
const kZeconnectEraseWait = Duration(seconds: 10);

class ZeconnectHub extends ChangeNotifier {
  ZeconnectHub(
    this._ref, {
    SecretStrings? secrets,
    http.Client Function()? httpClient,
    ZeconnectLedger? ledger,
  }) : _httpClient = httpClient ?? ZeconnectNetworkClient.new,
       _secrets = secrets ?? AppSecretStrings(),
       _ledger = ledger ?? VizorLedger(_ref);

  final Ref _ref;
  final ZeconnectLedger _ledger;
  final http.Client Function() _httpClient;
  final SecretStrings _secrets;

  WalletConnector? _connector;
  Future<void>? _opening;

  /// Why the feature cannot run here; null when it can.
  ZeconnectUnavailable? unavailable;

  /// The account this pairing pays from and answers for, chosen when the
  /// person confirmed the pairing.
  String? accountUuid;

  late final RecordStore records = RecordStore(
    _secrets,
    kZeconnectRecordsKey,
    pending: _isPending,
  );
  late final TxQueryStore txQueries = TxQueryStore(_secrets);

  WalletConnector? get connector => _connector;

  /// Polling is wanted: set by [ensureOpen] and [openForRequests], cleared
  /// by [pause] and [close]. The connector's timer runs only while there is
  /// also something to poll for ([_hasWork]).
  bool _polling = false;

  /// The connector's poll timer is running.
  bool _timerRunning = false;

  /// The wallet locked ([pause]) and has not been opened since: nothing
  /// reads the mailbox, not even a wake ([pollOnWake]).
  bool _paused = false;

  /// Counts [pause] and [close] calls, so an open that finishes after one
  /// does not start polling.
  int _holds = 0;

  /// Counts [close] calls, so an open that finishes after one is dropped.
  int _closes = 0;

  /// True once the stored pairing is open and every request it already
  /// decided on has been answered ([recoverAnswered]).
  bool _recovered = false;

  /// Request ids (hex) shown on a review screen in this process, whether
  /// the person opened it from the list or it was opened for them.
  final Set<String> _surfaced = {};

  /// Review screens currently mounted.
  int _reviewsOpen = 0;

  /// Request ids (hex) with a review screen pushed or mounted, on any
  /// navigator: a second review of the same request is not opened.
  final Set<String> _reviewing = {};

  /// What this process recorded, and what was recorded for the requests open
  /// when it started, by request id hex: readable while the wallet is locked
  /// or refuses a write, when [records] is not. Once [_recordsRead], an open
  /// request without an entry here has no record. Bounded as [records] is.
  final Map<String, RequestRecord> _recorded = {};
  bool _recordsRead = false;

  @visibleForTesting
  Map<String, RequestRecord> get recordedForTest => _recorded;

  /// Approved requests being paid, by request id hex. It outlives [close]: a
  /// signing under way goes on without the connection.
  final Map<String, Future<PayEnd>> _paying = {};

  /// Ids (hex) recorded as being signed that have not passed the
  /// connector's gate: nothing is signed for them.
  final Set<String> _ungated = {};

  /// Counts the times the records were deleted or let go of
  /// ([_forgetPairing], [close]), so an outcome that comes after one is not
  /// written back.
  int _wipes = 0;

  /// The store may hold the account and the records of a pairing: they go
  /// when it ends ([_forgetPairing]).
  bool _keepsPairing = false;

  /// [_forgetPairing] under way.
  Future<void>? _forgetting;

  /// Approvals, answers and disconnects under way. A wake waits for them.
  int _deciding = 0;
  bool _wakeWaits = false;

  VizorConnectorStore? _store;

  bool _disposed = false;

  /// Opens the stored pairing, if any, and starts polling. Needs an unlocked
  /// session: a locked keychain read throws, the open is refused, and
  /// nothing stored is touched.
  /// A lock ([pause]) while the open is under way holds: polling then
  /// waits for the next open after the unlock.
  Future<void> ensureOpen() async {
    final holds = _holds;
    await _ensureOpen();
    _forgetEnded();
    if (holds == _holds) _startPolling();
  }

  /// [ensureOpen] at app start, after an unlock and on a route change. With
  /// nothing stored, the cost is the open's keychain reads.
  Future<void> openForRequests() => ensureOpen();

  /// Stops polling (the wallet locked). The connector stays open; the next
  /// [openForRequests] or [ensureOpen] resumes it.
  void pause() {
    _holds++;
    _polling = false;
    _paused = true;
    _syncTimer();
  }

  /// Drops the open connector without touching the store (the wallet was
  /// reset): the next open reads the store again.
  void close() {
    _holds++;
    _closes++;
    _polling = false;
    _timerRunning = false;
    _recovered = false;
    _opening = null;
    _connector?.removeListener(_onConnector);
    _connector?.dispose();
    _connector = null;
    accountUuid = null;
    unavailable = null;
    _surfaced.clear();
    _reviewing.clear();
    _recorded.clear();
    _recordsRead = false;
    _keepsPairing = false;
    _wipes++;
    notifyListeners();
  }

  /// Ends the connection because the wallet is about to be erased, or the
  /// account [forAccount] when that is the one it pays from (§5.4). Every
  /// request without an answer is answered, then Revoke is sent and nothing
  /// of the connection is left here.
  ///
  /// Gives up after [wait], so that an erase without a network finishes. The
  /// app then hears nothing: its requests stay pending there. So it is for a
  /// wallet locked since it started, whose saved connection cannot be read.
  /// Never throws.
  Future<void> endForErase({
    String? forAccount,
    Duration wait = kZeconnectEraseWait,
  }) async {
    if (!kZeconnectEnabled) return;
    try {
      await _ensureOpen().timeout(wait);
    } on Object catch (e) {
      debugPrint('zeconnect: not opened before the erase: ${e.runtimeType}');
    }
    final c = _connector;
    if (c == null || (forAccount != null && accountUuid != forAccount)) return;
    pause();
    try {
      await _endErased(c).timeout(wait);
    } on Object catch (e) {
      debugPrint('zeconnect: the app may not know: ${e.runtimeType}');
    }
    close();
    for (final (what, delete) in [
      ('connection', () => _secrets.delete(kZeconnectConnectorKey)),
      ('account', () => _secrets.delete(kZeconnectAccountKey)),
      // After every write under way.
      ('records', records.clear),
      ('transaction queries', () => _secrets.delete(kZeconnectTxQueriesKey)), // l10n-ignore: log label
    ]) {
      try {
        await delete();
      } on Object catch (e) {
        debugPrint('zeconnect: $what not deleted: ${e.runtimeType}');
      }
    }
  }

  /// The answers and the Revoke of [endForErase], from memory only.
  Future<void> _endErased(WalletConnector c) async {
    try {
      await _store?.detach();
    } on Object catch (e) {
      debugPrint('zeconnect: saved connection not deleted: ${e.runtimeType}');
    }
    switch (c.phase) {
      case WalletPhase.idle:
        // A frame still to send, such as the Revoke of a disconnect made
        // offline.
        if (c.outboxLength > 0) await c.poll();
      case WalletPhase.handshaking || WalletPhase.confirming:
        await c.reject();
      case WalletPhase.paired:
        // Requests still at the mailbox are read and answered too (§5.4).
        // An answer that could not be sent is tried once more: nothing is
        // left here to send it later.
        if (await c.revoke() is Deferred) await c.poll();
    }
  }

  /// Whether the open session has the request [requestIdHex] without an
  /// answer, to be decided or being signed. False once it expired or was
  /// withdrawn before signing began, and as soon as either side ended the
  /// session: it must not be signed from then on (§5.4, §6.7).
  bool holds(String requestIdHex) {
    final c = _connector;
    return c != null &&
        c.phase == WalletPhase.paired &&
        (c.requests.any((r) => r.requestIdHex == requestIdHex) ||
            c.swapRequests.any((r) => r.requestIdHex == requestIdHex));
  }

  /// Why [requestId] cannot be approved now, or null when it can.
  SigningBar? signingBar(Uint8List requestId) {
    final c = _connector;
    return c == null ? SigningBar.ended : c.signingBar(requestId);
  }

  /// Whether a session is open.
  bool get paired => _connector?.phase == WalletPhase.paired;

  /// Whether the app has, or will have, the answer whose sending ended as
  /// [sent]: a refused one is recorded and sent after a restart while the
  /// session lasts.
  bool reaches(Outcome<void> sent) => sent is! Refused || paired;

  /// Whether the app, not this wallet, ended the last session.
  bool get endedByApp => _connector?.ended == SessionEnd.byApp;

  /// The record of [requestId], or null when there is none. Throws when the
  /// store is needed and cannot be read: not for a request of this session,
  /// one that [holds] lists or that [pending] says the connector still has.
  Future<RequestRecord?> _recordOf(
    Uint8List requestId, {
    bool pending = false,
  }) async {
    final key = hexOf(requestId);
    if (_recorded[key] case final rec?) return rec;
    if (_recordsRead && (pending || holds(key))) return null;
    return (await records.load())[requestId];
  }

  /// Whether the request [idHex] still waits for its result: its record is
  /// never dropped. So is none while no connection says.
  bool _isPending(String idHex) => _connector?.isPending(idHex) ?? true;

  /// Records [rec] for [requestId]. A store that refuses the write leaves it
  /// readable in this process ([_recorded]). Nothing is recorded once the
  /// pairing ended.
  Future<void> _keep(Uint8List requestId, RequestRecord rec) async {
    if (!_keepsPairing || _forgetting != null) return;
    final key = hexOf(requestId);
    _recorded.remove(key); // the latest decided is the last
    _recorded[key] = rec;
    RequestRecords(_recorded).dropOldUnsigned(pending: _isPending);
    try {
      await records.put(requestId, rec);
    } on Object catch (e) {
      debugPrint('zeconnect: answer not stored: ${e.runtimeType}');
    }
  }

  /// [rec] recorded for [requestId], or the record it already has: a request
  /// is decided once.
  Future<RequestRecord> _decide(Uint8List requestId, RequestRecord rec) async {
    final held = await _recordOf(requestId) ?? _recorded[hexOf(requestId)];
    if (held != null) return held;
    await _keep(requestId, rec);
    return rec;
  }

  void _startPolling() {
    if (_connector == null || _polling) return;
    _polling = true;
    _paused = false;
    _syncTimer();
  }

  /// A pairing or session, a frame still to send (the Revoke of a disconnect
  /// made offline outlives its session), or a mailbox copy still to delete.
  static bool _hasWork(WalletConnector c) =>
      c.phase != WalletPhase.idle || c.outboxLength > 0 || c.pendingDeletes > 0;

  /// Runs the connector's poll timer while polling is wanted and there is
  /// something to poll for, and stops it otherwise.
  void _syncTimer() {
    final c = _connector;
    if (c == null) return;
    final run = _polling && _hasWork(c);
    if (run == _timerRunning) return;
    _timerRunning = run;
    run ? c.start() : c.stop();
  }

  /// The connector announces the end of every action, polls included.
  void _onConnector() {
    _syncTimer();
    _forgetEnded();
    notifyListeners();
  }

  /// Forgets a pairing either side ended. A store that refuses is asked again
  /// at the next action and the next [ensureOpen].
  void _forgetEnded() {
    final c = _connector;
    if (c != null && _keepsPairing && !c.sessionHeld) _forgetPairing().ignore();
  }

  /// Deletes what is stored of a pairing that ended: its transaction query
  /// count, its account and its records. The records go last: while they are
  /// there the next open knows of the rest. Throws what the store throws.
  Future<void> _forgetPairing() =>
      _forgetting ??= _forget().whenComplete(() => _forgetting = null);

  Future<void> _forget() async {
    _wipes++;
    accountUuid = null;
    _recorded.clear();
    await txQueries.clear();
    await _secrets.delete(kZeconnectAccountKey);
    await records.clear();
    _keepsPairing = false;
  }

  /// Runs [f], an action of the person's, ahead of any wake that comes
  /// meanwhile, which is then read after it.
  Future<T> _decision<T>(Future<T> Function() f) async {
    _deciding++;
    try {
      return await f();
    } finally {
      if (--_deciding == 0 && _wakeWaits) {
        _wakeWaits = false;
        unawaited(pollOnWake());
      }
    }
  }

  Future<void> _ensureOpen() {
    final opening = _opening;
    if (opening != null) return opening;
    late final Future<void> f;
    f = _open().whenComplete(() {
      // An open that was refused, or could not answer what was already
      // decided, is retried by the next call; one overtaken by [close] leaves
      // the newer one in place.
      if (!_recovered && identical(_opening, f)) _opening = null;
      if (!_disposed) notifyListeners();
    });
    return _opening = f;
  }

  /// The oldest request not yet shown on a review screen in this process,
  /// payment requests before swap requests; null while the pairing is not
  /// open and recovered, or a review screen is mounted.
  Object? get nextUnsurfaced => _reviewsOpen > 0 ? null : _oldestUnshown;

  /// Whether a request not yet shown waits for the open review to close.
  bool get requestWaits => _reviewsOpen > 0 && _oldestUnshown != null;

  Object? get _oldestUnshown {
    final c = _connector;
    if (c == null || !_recovered || c.phase != WalletPhase.paired) return null;
    for (final r in requests) {
      if (!_surfaced.contains(r.requestIdHex)) return r;
    }
    for (final r in swapRequests) {
      if (!_surfaced.contains(r.requestIdHex)) return r;
    }
    return null;
  }

  /// The payment requests the person may decide on, oldest first: none that
  /// expired, was withdrawn, or is being signed.
  List<IncomingRequest> get requests => [
    for (final r in _connector?.requests ?? const <IncomingRequest>[])
      if (!r.signing) r,
  ];

  /// The swap requests the person may decide on, as [requests]: never one
  /// restored that zeconnect's rules now refuse, which is answered from the
  /// record ([_recordedAnswer]).
  List<IncomingSwapRequest> get swapRequests => [
    for (final r in _connector?.swapRequests ?? const <IncomingSwapRequest>[])
      if (!r.refused && !r.signing) r,
  ];

  /// Claims [requestIdHex] for a review screen about to be pushed: false
  /// when one is already pushed or mounted, and then nothing is pushed.
  /// A claimed request is not returned by [nextUnsurfaced] again.
  bool claimReview(String requestIdHex) {
    if (!_reviewing.add(requestIdHex)) return false;
    _surfaced.add(requestIdHex);
    return true;
  }

  /// A wake (§2.2) while paired: the app stored a request and brought Vizor
  /// forward. Reads the mailbox now, not at the next tick, so the review
  /// opens as Vizor comes up. False, reading nothing, unless paired: a wake
  /// during a handshake is the Connect screen's. Locked ([pause]), it reads
  /// nothing either: unlocking starts polling, which reads the request then.
  /// Any app can send wakes: however many arrive, one read waits, and while an
  /// approval, answer or disconnect is under way it waits for that.
  Future<bool> pollOnWake() async {
    final c = _connector;
    if (_disposed || _paused || c == null || c.phase != WalletPhase.paired) {
      return false;
    }
    if (_deciding > 0) {
      _wakeWaits = true;
      return true;
    }
    await c.onForeground();
    return true;
  }

  /// A review screen for [requestIdHex] is mounted. The request counts as
  /// shown from now on.
  void reviewOpened(String requestIdHex) {
    _surfaced.add(requestIdHex);
    _reviewing.add(requestIdHex);
    _reviewsOpen++;
  }

  /// The review screen for [requestIdHex] was unmounted; it may be opened
  /// again. Listeners hear of it after the current frame's teardown, never
  /// during it.
  void reviewClosed(String requestIdHex) {
    _reviewing.remove(requestIdHex);
    if (_reviewsOpen > 0) _reviewsOpen--;
    scheduleMicrotask(() {
      if (!_disposed) notifyListeners();
    });
  }

  /// The connector this hub opens.
  @visibleForTesting
  WalletConnector newConnector(Network network) => WalletConnector(
    wallet: vizorHello(network),
    // The mailbox traffic takes the wallet's route: Tor when it is on.
    httpClient: _httpClient(),
    store: _store = VizorConnectorStore(_secrets),
    requestStatus: _requestStatus,
    txStatus: _txStatus,
    recordedAnswer: _recordedAnswer,
  );

  Future<void> _open() async {
    final closes = _closes;
    if (_connector == null) await _openConnector();
    final c = _connector;
    if (closes != _closes || c == null) return;
    if (c.sessionHeld) {
      await recoverAnswered();
    } else {
      if (accountUuid != null ||
          await _secrets.read(kZeconnectRecordsKey) != null) {
        // The pairing ended before this process could delete them.
        _keepsPairing = true;
        await _forgetPairing().catchError((Object _) {}); // [_forgetEnded]
      }
      _recordsRead = true;
    }
    if (closes == _closes) _recovered = true;
  }

  /// Sets [_connector], or [unavailable], or neither when overtaken by
  /// [close].
  Future<void> _openConnector() async {
    if (!kZeconnectEnabled) {
      unavailable = const ZeconnectUnavailable(
        ZeconnectUnavailableKind.notInBuild,
      );
      return;
    }
    if (!zeconnectAvailable) {
      unavailable = const ZeconnectUnavailable(
        ZeconnectUnavailableKind.notOnDevice,
      );
      return;
    }
    final vizorNetwork = _ref.read(rpcEndpointProvider).networkName;
    final network = zeconnectRegtestBridge(vizorNetwork)
        ? Network.test
        : zeconnectNetwork(vizorNetwork);
    if (network == null) {
      unavailable = const ZeconnectUnavailable(
        ZeconnectUnavailableKind.network,
      );
      return;
    }
    final c = newConnector(network);
    final closes = _closes;
    final opened = await c.open();
    if (closes != _closes) {
      c.dispose();
      return;
    }
    if (opened is Refused) {
      unavailable = ZeconnectUnavailable(
        ZeconnectUnavailableKind.savedConnectionUnreadable,
        opened.cause,
      );
      c.dispose();
      return;
    }
    final account = await _secrets.read(kZeconnectAccountKey);
    if (closes != _closes) {
      c.dispose();
      return;
    }
    accountUuid = account;
    unavailable = null;
    _connector = c;
    _keepsPairing = c.sessionHeld;
    c.addListener(_onConnector);
  }

  /// Answers every queued request this wallet already decided on: a crash
  /// between recording a decision and sending it, or while signing.
  @visibleForTesting
  Future<void> recoverAnswered() async {
    final c = _connector;
    if (c == null) return;
    final all = await records.load();
    for (final id in [
      for (final r in c.requests) r.requestId,
      for (final r in c.swapRequests) r.requestId,
    ]) {
      if (all[id] case final rec?) _recorded[hexOf(id)] = rec;
    }
    _recordsRead = true;
    for (final r in c.requests) {
      if (_paying.containsKey(r.requestIdHex)) continue;
      final rec = all[r.requestId];
      if (rec == null && !r.signing) continue;
      // Signing began, and what came of it is not recorded: in doubt (§6.3).
      await c.answer(
        r.requestId,
        rec == null ? const BuiltUnsent() : answerFromRecord(rec),
      );
    }
    for (final r in c.swapRequests) {
      if (_paying.containsKey(r.requestIdHex)) continue;
      final rec = all[r.requestId];
      if (rec == null) continue;
      final a = answerFromRecord(rec);
      final built = a is Broadcast || a is BuiltUnsent;
      if (built && rec.deposit == null) {
        // A built swap answer needs its deposit (§6.6); a record without
        // one stays queued for the person rather than being answered
        // wrongly.
        debugPrint('zeconnect: swap record without a deposit; left queued');
        continue;
      }
      await c.answerSwap(r.requestId, a, deposit: built ? rec.deposit : null);
    }
  }

  /// The package a pairing of §2.2 returns to on approval (Android).
  String? returnPackage;

  /// A handed-over offer can be returned from (§2.2), and then no code is
  /// compared: on iOS always, since the app is reached by its own return
  /// link as a Universal Link; on Android only with [returnPackage], set
  /// when the app that handed it over shared its identity.
  Future<Outcome<String>> pair(String offerText, {bool handedOver = false, String? returnPackage}) async {
    await ensureOpen();
    final c = _connector;
    if (c == null) return Refused(unavailable ?? StateError('not open'));
    // Set before the handshake starts: the wake of §2.2 is announced while
    // it runs, and is sent to this package.
    final before = this.returnPackage;
    this.returnPackage = handedOver ? returnPackage : null;
    final o = await c.pairFromOfferText(
      offerText,
      handedOver: handedOver,
      canReturn: handedOver &&
          (defaultTargetPlatform == TargetPlatform.iOS || returnPackage != null),
    );
    if (o is! Done) this.returnPackage = c.phase == WalletPhase.idle ? null : before;
    return o;
  }

  /// Two offers were handed over at once (§2.2): neither pairs, and a
  /// handed-over pairing under way ends with them.
  Future<void> refuseConcurrentOffers() async {
    final c = _connector;
    await c?.endHandedOverPairing();
    if (c?.phase == WalletPhase.idle) returnPackage = null;
  }

  /// The codes match, or the person approved the app (§2.2: the value is
  /// the return to deliver). [account] pays this app's requests from now on.
  Future<Outcome<HandoffReturn?>> confirm(String account) async {
    final c = _connector!;
    // Refused by the connector: the account of a pairing it holds stays.
    if (c.phase != WalletPhase.confirming) return c.confirm();
    // Of the pairing before this one.
    if (_keepsPairing || _forgetting != null) await _forgetPairing();
    await _secrets.write(kZeconnectAccountKey, account);
    // Set before the connector is paired: it answers for this account from
    // then on.
    accountUuid = account;
    final o = await c.confirm();
    _keepsPairing = c.sessionHeld;
    if (o is Done) {
      _recorded.clear();
      await txQueries.clear();
    } else {
      accountUuid = null;
      await _secrets.delete(kZeconnectAccountKey);
    }
    notifyListeners();
    return o;
  }

  Future<Outcome<void>> reject() => _connector!.reject();

  /// Ends the connection (§5.4): the app hears of every request without an
  /// answer, then of the end. When the end cannot be saved the records stay,
  /// since the stored connection may open again.
  Future<Outcome<void>> disconnect() => _decision(() async {
    final c = _connector!;
    final o = await c.revoke();
    if (c.sessionHeld) return o;
    await _forgetPairing();
    notifyListeners();
    return o;
  });

  /// Records [answer] for [requestId], then sends it. The record is written
  /// first so that a status query, or a restart, reads what was answered. A
  /// request recorded before is answered from that record. Refused, recording
  /// nothing, when the session no longer holds it, it is being paid, or its
  /// signing began and its record is gone: a transaction for it may exist.
  Future<Outcome<void>> answer(Uint8List requestId, Answer answer) =>
      _decision(() async {
        if (await _notAnswerable(requestId) case final why?) return Refused(why);
        final c = _connector!;
        final rec = await _decide(requestId, recordFor(answer));
        return c.answer(requestId, answerFromRecord(rec));
      });

  /// Records [answer], which built no deposit, for swap request [requestId],
  /// then sends it. As [answer].
  Future<Outcome<void>> answerSwap(Uint8List requestId, Answer answer) =>
      _decision(() async {
        if (await _notAnswerable(requestId) case final why?) return Refused(why);
        final c = _connector!;
        final rec = await _decide(requestId, recordFor(answer));
        return c.answerSwap(
          requestId,
          answerFromRecord(rec),
          deposit: rec.deposit,
        );
      });

  Future<Object?> _notAnswerable(Uint8List requestId) async {
    final key = hexOf(requestId);
    if (!holds(key)) return _notHeld;
    if (_paying.containsKey(key)) {
      return const SigningRefused(SigningBar.begun);
    }
    if (signingBar(requestId) == SigningBar.begun &&
        await _recordOf(requestId) == null) {
      return const SigningRefused(SigningBar.begun);
    }
    return null;
  }

  static final _notHeld = StateError('the session holds no such request');

  /// Pays the approved [request] with [send] and answers the app. [outputs]
  /// are what the transaction pays, each address with its zatoshi; [deposit]
  /// is where a swap's deposit goes.
  ///
  /// The request is recorded as being signed, with the height after which
  /// nothing signed for it can be mined, and then passes the connector's gate
  /// ([WalletConnector.markSigning]). Only then does [send] run, at most once
  /// for a request. Otherwise nothing is signed, [release] runs, and the end
  /// says why. A request with a record is answered from it.
  ///
  /// [send] returns null when it stopped because the session ended before it
  /// signed. When it throws it may have signed: in doubt (§6.3).
  Future<PayEnd> pay(
    PendingRequest request,
    Future<Answer?> Function(SigningWindow window) send, {
    required List<(String, int)> outputs,
    required String Function(Object error) notRecorded,
    Future<void> Function()? release,
    SwapDeposit? deposit,
  }) {
    final key = request.requestIdHex;
    if (_paying[key] case final running?) {
      return running.whenComplete(() => release?.call());
    }
    final paying = _decision(
      () => _payOnce(
        request,
        send,
        outputs: outputs,
        notRecorded: notRecorded,
        release: release,
        deposit: deposit,
      ),
    );
    _paying[key] = paying;
    return paying.whenComplete(() {
      _paying.remove(key);
      if (!_disposed) notifyListeners();
    });
  }

  Future<PayEnd> _payOnce(
    PendingRequest request,
    Future<Answer?> Function(SigningWindow window) send, {
    required List<(String, int)> outputs,
    required String Function(Object error) notRecorded,
    Future<void> Function()? release,
    SwapDeposit? deposit,
  }) async {
    final id = request.requestId;
    final key = request.requestIdHex;
    final c = _connector;
    if (c == null || !paired) {
      await release?.call();
      return const PayEnd.sessionEnded();
    }
    Future<PayEnd> tell(RequestRecord rec) async {
      final a = answerFromRecord(rec);
      final built = a is Broadcast || a is BuiltUnsent;
      // A built swap answer needs its deposit (SWAP §2): without one the
      // request stays, as in [recoverAnswered].
      if (request is IncomingSwapRequest && built && rec.deposit == null) {
        return const PayEnd.recordsUnreadable();
      }
      final sent = request is IncomingSwapRequest
          ? await c.answerSwap(id, a, deposit: rec.deposit)
          : await c.answer(id, a);
      return PayEnd(a, told: reaches(sent));
    }

    Future<PayEnd> unsigned(String reason) async {
      final rec = recordFor(notBuilt(reason));
      await _keep(id, rec);
      return tell(rec);
    }

    final wipes = _wipes;
    RequestRecord? held;
    try {
      held = await _recordOf(id);
      if (held == null && signingBar(id) == SigningBar.begun) {
        throw StateError('no record of a request being signed');
      }
    } on Object catch (e) {
      // It may have been signed before, and only the record would say.
      debugPrint('zeconnect: records not read: ${e.runtimeType}');
      await release?.call();
      if (request is IncomingSwapRequest) {
        return const PayEnd.recordsUnreadable();
      }
      held = const RequestRecord(RecordState.builtUnsent);
      _recorded[key] = held;
      return tell(held);
    }
    if (held != null) {
      await release?.call();
      return tell(held);
    }
    final SigningWindow window;
    try {
      window = await _signingWindow(outputs);
    } on Object catch (e) {
      debugPrint('zeconnect: no signing window: ${e.runtimeType}');
      await release?.call();
      if (signingBar(id) case final bar?) return PayEnd.notSigned(bar);
      return unsigned(notRecorded(e));
    }
    // The pairing ended meanwhile: nothing is recorded for it any more.
    if (wipes != _wipes) {
      await release?.call();
      return const PayEnd.notSigned(SigningBar.ended);
    }
    final rec = RequestRecord(
      RecordState.signing,
      deposit: deposit,
      window: window,
    );
    _ungated.add(key);
    try {
      // Before the write: the connector may ask for the record meanwhile.
      if (_recorded.putIfAbsent(key, () => rec) case final now
          when !identical(now, rec)) {
        _ungated.remove(key);
        await release?.call();
        return await tell(now);
      }
      await records.put(id, rec);
    } on Object catch (e) {
      debugPrint('zeconnect: request not recorded: ${e.runtimeType}');
      _ungated.remove(key);
      if (identical(_recorded[key], rec)) _recorded.remove(key);
      await release?.call();
      if (signingBar(id) case final bar?) return PayEnd.notSigned(bar);
      return unsigned(notRecorded(e));
    }
    // Asked last: a withdrawal, the end time or a Revoke that came meanwhile
    // stops the signing here.
    final gate = await c.markSigning(id);
    _ungated.remove(key);
    if (gate is! Done) {
      await release?.call();
      final bar = switch (gate) {
        Refused(cause: SigningRefused(:final bar)) => bar,
        _ => null, // the mark could not be stored
      };
      // Signing began before: its record stands.
      if (bar == SigningBar.begun) return const PayEnd.notSigned(SigningBar.begun);
      // So does an answer given meanwhile ([_recordedAnswer]).
      if (wipes == _wipes && identical(_recorded[key], rec)) {
        final end = await unsigned(switch (bar) {
          SigningBar.expired => requestExpiredReason,
          SigningBar.withdrawn => requestWithdrawnReason,
          SigningBar.refused when request is IncomingSwapRequest =>
            refusedSwapReason,
          SigningBar.refused => refusedPayeeReason,
          null => notRecorded(StateError('its start was not stored')),
          _ => disconnectedReason,
        });
        if (bar == null) return end;
      }
      return PayEnd.notSigned(bar ?? SigningBar.ended);
    }
    Answer? a;
    try {
      a = await send(window);
    } on Object catch (e) {
      debugPrint('zeconnect: send stopped: ${e.runtimeType}');
      a = const BuiltUnsent(reason: sendStoppedReason);
    }
    final built = a is Broadcast || a is BuiltUnsent;
    final out = recordFor(
      a ?? const NotBuilt(disconnectedReason),
      deposit: built ? deposit : null,
      window: window,
    );
    if (wipes == _wipes) await _keep(id, out);
    if (a == null) return const PayEnd.sessionEnded();
    if (wipes != _wipes || !holds(key)) return PayEnd(a, told: false);
    return tell(out);
  }

  /// What a doubt about a signing that starts now is settled from
  /// ([settleDoubt]). Throws when Vizor cannot say after which height nothing
  /// signed now can be mined, or says one it has already scanned.
  Future<SigningWindow> _signingWindow(List<(String, int)> outputs) async {
    if (accountUuid == null) throw StateError('no account for this connection');
    final from = await _ledger.scannedTo();
    final expiry = await _ledger.latestExpiry();
    if (expiry <= from) {
      throw StateError('expiry height $expiry is not above $from');
    }
    return SigningWindow(
      from: from,
      until: expiry + signingMargin,
      outputs: outputs,
    );
  }

  /// Whether a transaction proposed by now can only be mined within
  /// [window]. False when that is not known.
  Future<bool> endsWithin(SigningWindow window) async {
    try {
      return await _ledger.latestExpiry() <= window.until;
    } on Object catch (e) {
      debugPrint('zeconnect: expiry height not known: ${e.runtimeType}');
      return false;
    }
  }

  // ------------------------------------------------------------ queries

  Future<Map<String, HistoryTx>> _history() async {
    final account = accountUuid;
    if (account == null) throw StateError('no account for this connection');
    return _ledger.history(account);
  }

  /// §6.4 from the record, whose doubt is settled first when it can be. One
  /// being paid in this process stays in doubt, however long that takes.
  Future<RequestReport> _requestStatus(Uint8List requestId) async {
    final key = hexOf(requestId);
    var rec = await _recordOf(requestId);
    if (rec != null && rec.inDoubt && !_paying.containsKey(key)) {
      rec = await _settled(requestId, rec);
    }
    return requestReport(rec, _history);
  }

  /// [rec], or what it became once its doubt is settled (§6.3, "Doubt
  /// ends"), recorded so that it stays so.
  Future<RequestRecord> _settled(Uint8List requestId, RequestRecord rec) async {
    final key = hexOf(requestId);
    final account = accountUuid;
    final window = rec.window;
    if (account == null || window == null) return rec;
    final others = {...(await records.load()).byId, ..._recorded}..remove(key);
    final now = await settleDoubt(
      rec,
      scannedTo: _ledger.scannedTo,
      paying: (outputs) =>
          _ledger.paying(account, outputs, above: window.from),
      claimed: (txid) =>
          others.values.any((r) => r.txid?.toLowerCase() == txid),
    );
    if (!identical(now, rec)) await _keep(requestId, now);
    return now;
  }

  /// The answer to a request the person no longer decides (it expired, was
  /// withdrawn, breaks zeconnect's rules, or the connection ends): what is
  /// recorded for it, or notBuilt for [reason] when nothing is or its signing
  /// has not passed the gate. That answer is recorded too, so a status query
  /// reads the same. Throws, which the app hears as in doubt, when the records
  /// cannot be read, or signing began and none says how it went.
  Future<RecordedAnswer> _recordedAnswer(
    PendingRequest r,
    String reason,
  ) async {
    if (_connector == null) throw StateError('the connection is closed');
    final fresh = recordFor(NotBuilt(reason));
    final RequestRecord rec;
    if (!r.signing && _ungated.contains(r.requestIdHex)) {
      await _keep(r.requestId, rec = fresh);
    } else {
      final held =
          await _recordOf(r.requestId, pending: true) ??
          _recorded[r.requestIdHex];
      if (held == null && r.signing) {
        throw StateError('no record of a request being signed');
      }
      rec = held ?? fresh;
      if (held == null) await _keep(r.requestId, fresh);
    }
    return (answer: answerFromRecord(rec), deposit: rec.deposit);
  }

  Future<List<TxReport>> _txStatus(List<Uint8List> txids) async {
    final account = accountUuid;
    final scanned = account != null && _ledger.fullyScanned(account);
    return txReports(
      txids,
      fullyScanned: scanned,
      admitted: scanned
          ? await txQueries.admit([for (final id in txids) hexOf(id)], DateTime.now().millisecondsSinceEpoch ~/ 1000)
          : const {},
      history: scanned ? await _history() : const {},
    );
  }

  @override
  void dispose() {
    _disposed = true;
    _connector?.removeListener(_onConnector);
    _connector?.dispose();
    super.dispose();
  }
}

final zeconnectHubProvider = Provider<ZeconnectHub>((ref) {
  final hub = ZeconnectHub(ref);
  ref.onDispose(hub.dispose);
  return hub;
});

/// Calls [poll] ([ZeconnectHub.pollOnWake]) as Vizor comes to the front: an
/// app that stored a request opened Vizor (on Android by its package, with no
/// wake link) or the person switched to it.
AppLifecycleListener pollOnResume(Future<bool> Function() poll) =>
    AppLifecycleListener(onResume: () => unawaited(poll()));
