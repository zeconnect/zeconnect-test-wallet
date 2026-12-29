// l10n-ignore-file: the zeconnect screens are shown in English only
/// What Vizor shows and answers of a paired app's request (zeconnect CONNECT
/// §6.2–§6.5), as pure functions. The records and the answers read from them
/// are the package's.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:zeconnect_wallet/zeconnect_wallet.dart' hide txReports;

export 'package:zeconnect_wallet/zeconnect_wallet.dart'
    show
        HistoryTx,
        RecordState,
        RequestRecord,
        RequestRecords,
        SendEnd,
        SigningWindow,
        answerForSend,
        answerFromRecord,
        recordFor,
        requestReport,
        requestTotalZat,
        txidBytes;

/// One payment of a request as Vizor's own ZIP 321 reader reads it: what the
/// proposal pays, and what the review shows of it (§6.2 rule 13).
class ReviewPayment {
  const ReviewPayment({
    required this.address,
    required this.amountZat,
    this.label,
    this.memo,
    this.message,
    this.transparent = false,
  });

  final String address;
  final int amountZat;

  /// [address] is transparent: the review says that the address and the
  /// amount are public (§6.2 rule 13). As the core read the address.
  final bool transparent;

  /// The app's name for the payee, not checked against [address].
  final String? label;

  /// The text sent to the payee with the payment; null for none.
  final String? memo;

  /// The app's text for the payer, sent to nobody; null for none.
  final String? message;
}

/// Whether every character of [s] shows as it is: none that breaks, reorders
/// or hides text (§6.2 rule 8). [lineFeed] allows U+000A, as in a memo
/// (rule 6).
bool isShownText(String s, {bool lineFeed = false}) =>
    s.runes.every((c) => (lineFeed && c == 0x0A) || !_unshown(c));

bool _unshown(int c) =>
    c <= 0x1F ||
    (c >= 0x7F && c <= 0x9F) ||
    c == 0x00AD ||
    c == 0x180E ||
    c == 0x200B ||
    c == 0x2028 ||
    c == 0x2029 ||
    (c >= 0x202A && c <= 0x202E) ||
    (c >= 0x2060 && c <= 0x2064) ||
    (c >= 0x2066 && c <= 0x2069) ||
    c == 0xFEFF ||
    (c >= 0xFFF9 && c <= 0xFFFB) ||
    (c >= 0xE0000 && c <= 0xE007F);

/// How an approval or an open review ended.
class PayEnd {
  const PayEnd(Answer this.answer, {this.told = true}) : bar = null;

  /// Nothing was signed, since [bar] stood in the way before signing began:
  /// the request expired, the app withdrew it, or the session ended.
  const PayEnd.notSigned(SigningBar this.bar) : answer = null, told = false;

  /// The session ended before signing began, and there is nobody to answer
  /// (§5.4).
  const PayEnd.sessionEnded() : this.notSigned(SigningBar.ended);

  /// Nothing was signed and the app was sent nothing: Vizor's records cannot
  /// be read, and a swap's answer needs them (SWAP §2). The request stays.
  const PayEnd.recordsUnreadable() : answer = null, bar = null, told = false;

  final Answer? answer;

  /// What stopped the request before anything was signed; null with an
  /// [answer].
  final SigningBar? bar;

  /// False when the session ended before [answer] could be given to the app.
  final bool told;
}

/// Why the outputs Vizor's own ZIP 321 reader made of a request differ from
/// the payments the core checked, or null when they are the same payments
/// (§6.2 rule 9: each address its amount, one output per payment), each
/// under the same label, with the same memo and message. Compared as
/// multisets: order carries no meaning in a ZIP 321 request.
String? outputsMismatch(
  List<CheckedPayment> requested,
  List<ReviewPayment> read,
) {
  if (requested.length != read.length) {
    return 'The test wallet reads ${read.length} payments in this request, '
        'the app sent ${requested.length}.';
  }
  final want = <(String, int, String?, String?, String?), int>{};
  for (final p in requested) {
    final k = (p.address, p.amountZat, p.label, p.memo, p.message);
    want[k] = (want[k] ?? 0) + 1;
  }
  for (final p in read) {
    final k = (p.address, p.amountZat, p.label, p.memo, p.message);
    final n = want[k] ?? 0;
    if (n == 0) return 'The test wallet reads a payment the app did not send.';
    want[k] = n - 1;
  }
  return null;
}

/// §6.5 for [txids] (explorer byte order). Unread for every txid unless the
/// wallet has scanned to the chain tip: absent is said only of a history
/// read whole. Unread too for an id outside [admitted] ([TxQueryBudget]).
List<TxReport> txReports(
  List<Uint8List> txids, {
  required bool fullyScanned,
  required Set<String> admitted,
  required Map<String, HistoryTx> history,
}) {
  if (!fullyScanned) return [for (final _ in txids) TxReport.unread];
  return [
    for (final id in txids)
      switch (history[hexOf(id)]) {
        _ when !admitted.contains(hexOf(id)) => TxReport.unread,
        null => const TxReport(TxState.absent),
        final tx when tx.minedHeight > 0 => TxReport(
          TxState.mined,
          height: tx.minedHeight,
          receivedZat: tx.balanceDelta > 0 ? tx.balanceDelta : 0,
        ),
        final tx => TxReport(
          tx.expired ? TxState.expired : TxState.waiting,
          receivedZat: tx.balanceDelta > 0 ? tx.balanceDelta : 0,
        ),
      },
  ];
}

/// How many transaction ids a connected app may ask about for the first time
/// in 24 hours. Ids are public, so an app free to ask about all of them would
/// learn every receipt of the account (§8). Asking again costs nothing.
const kTxIdsPerDay = 200;

/// The transaction ids asked about in the last 24 hours, and when each was
/// first asked about (Unix seconds).
class TxQueryBudget {
  TxQueryBudget([Map<String, int>? asked]) : _asked = asked ?? {};
  final Map<String, int> _asked;

  factory TxQueryBudget.decode(String s) =>
      TxQueryBudget((jsonDecode(s) as Map<String, dynamic>).cast<String, int>().map(MapEntry.new));

  String encode() => jsonEncode(_asked);

  /// Those of [txids] that may be answered at [now], in the order asked, once
  /// each; the new ones among them are counted.
  Set<String> admit(List<String> txids, int now) {
    // a time after now was written before the clock was set back
    _asked.updateAll((_, at) => at > now ? now : at);
    _asked.removeWhere((_, at) => now - at >= Duration.secondsPerDay);
    final ok = <String>{};
    for (final id in txids) {
      if (!_asked.containsKey(id)) {
        if (_asked.length >= kTxIdsPerDay) continue;
        _asked[id] = now;
      }
      ok.add(id);
    }
    return ok;
  }
}

/// The answer for a request refused before anything was signed, its [reason]
/// in the form the core accepts.
NotBuilt notBuilt(String reason) => NotBuilt(clipReason(reason));
