import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_format.dart'
    show txidForDisplay;
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_logic.dart';
import 'package:zeconnect_wallet/zeconnect_wallet.dart'
    hide outputsMismatch, txReports;

// CONNECT §6.3 vector: testnet block 280003's v4 transaction, digest
// 3956b54c…bdf064, sent as these bytes (explorer order).
const explorer =
    '64f0bd7fe30ce23753358fe3a2dc835b8fba9c0274c4e2c54a6f73114cb55639';

String reversedHex(String hex) {
  final b = <String>[];
  for (var i = 0; i < hex.length; i += 2) {
    b.add(hex.substring(i, i + 2));
  }
  return b.reversed.join();
}

CheckedPayment pay(String a, int z, [String? label, String? memo, String? message]) =>
    CheckedPayment(address: a, amountZat: z, label: label, memo: memo, message: message);

ReviewPayment read(String a, int z, [String? label, String? memo, String? message]) =>
    ReviewPayment(address: a, amountZat: z, label: label, memo: memo, message: message);

void main() {
  group('txid byte order (§6.3)', () {
    test('a send result id goes out unreversed; a history id is reversed', () {
      final stored = reversedHex(explorer); // what the history keeps
      expect(stored, startsWith('3956b54c'));
      expect(stored, endsWith('bdf064'));
      expect(txidForDisplay(stored), explorer);
      expect(hexOf(txidBytes(explorer)!), explorer);
    });

    test('refuses what is not a 32-byte id', () {
      expect(txidBytes(null), isNull);
      expect(txidBytes(explorer.substring(2)), isNull); // 31 bytes
      expect(txidBytes('${explorer}00'), isNull); // 33 bytes
      expect(txidBytes('zz${explorer.substring(2)}'), isNull);
      expect(txidBytes('0' * 64), isNull); // all zero: no transaction
      expect(txidBytes(explorer.toUpperCase()), isNotNull);
    });
  });

  group('outputsMismatch (§6.2 rule 9)', () {
    final req = [pay('a', 1000, 'Alice'), pay('b', 2000)];
    test('the same payments, any order, pass', () {
      expect(outputsMismatch(req, [read('b', 2000, null), read('a', 1000, 'Alice')]), isNull);
    });
    test('a payment dropped is refused', () {
      expect(outputsMismatch(req, [read('a', 1000, 'Alice')]), contains('reads 1'));
    });
    test('a changed amount is refused', () {
      expect(outputsMismatch(req, [read('a', 1000, 'Alice'), read('b', 2001, null)]), isNotNull);
    });
    test('a re-routed payment is refused', () {
      expect(outputsMismatch(req, [read('a', 1000, 'Alice'), read('c', 2000, null)]), isNotNull);
    });
    test('a label moved to the other payment, dropped or changed is refused', () {
      for (final (a, b) in [(null, 'Alice'), (null, null), ('alice', null), ('Alice', 'Alice')]) {
        expect(
          outputsMismatch(req, [read('a', 1000, a), read('b', 2000, b)]),
          isNotNull,
          reason: '$a $b',
        );
      }
    });
    test('a memo or message other than the core read is refused, on either payment', () {
      final asked = [pay('a', 1, null, 'for a', 'hi'), pay('b', 2)];
      ReviewPayment a([String? memo = 'for a', String? message = 'hi']) => read('a', 1, null, memo, message);
      expect(outputsMismatch(asked, [read('b', 2), a()]), isNull);
      for (final (x, y) in [
        (a('for b'), read('b', 2)), (a(null), read('b', 2)), (a('for a', null), read('b', 2)), //
        (a('for a', 'ho'), read('b', 2)), (a(), read('b', 2, null, 'for b')), (a(null), read('b', 2, null, 'for a')),
      ]) {
        expect(outputsMismatch(asked, [x, y]), isNotNull);
      }
    });
    test('two identical payments are two outputs, not one counted twice', () {
      final twice = [pay('a', 5), pay('a', 5)];
      expect(outputsMismatch(twice, [read('a', 5, null), read('a', 5, null)]), isNull);
      expect(outputsMismatch(twice, [read('a', 5, null), read('a', 6, null)]), isNotNull);
      expect(outputsMismatch([pay('a', 5), pay('b', 5)], [read('a', 5, null), read('a', 5, null)]), isNotNull);
    });
  });

  group('isShownText (§6.2 rule 8)', () {
    test('ordinary text of any script, spaces and marks included, shows', () {
      for (final s in ['', 'For lunch', '점심 값', 'é e\u0301', '👩‍👩‍👧', '\u3000', 'a\u00A0b']) {
        expect(isShownText(s), isTrue, reason: s);
        expect(isShownText(s, lineFeed: true), isTrue, reason: s);
      }
    });
    test('each bound of the refused ranges is refused, and its neighbours are not', () {
      const ranges = [
        (0x00, 0x1F), (0x7F, 0x9F), (0xAD, 0xAD), (0x180E, 0x180E), (0x200B, 0x200B), //
        (0x2028, 0x2029), (0x202A, 0x202E), (0x2060, 0x2064), (0x2066, 0x2069), //
        (0xFEFF, 0xFEFF), (0xFFF9, 0xFFFB), (0xE0000, 0xE007F),
      ];
      bool inside(int c) => ranges.any((r) => c >= r.$1 && c <= r.$2);
      for (final (lo, hi) in ranges) {
        for (final c in [lo, hi]) {
          expect(isShownText('a${String.fromCharCode(c)}b'), isFalse, reason: c.toRadixString(16));
        }
        for (final c in [lo - 1, hi + 1]) {
          if (c < 0 || inside(c)) continue;
          expect(isShownText('a${String.fromCharCode(c)}b'), isTrue, reason: c.toRadixString(16));
        }
      }
    });
    test('a line feed shows in a memo alone; no other line break shows anywhere', () {
      expect(isShownText('a\nb', lineFeed: true), isTrue);
      expect(isShownText('a\nb'), isFalse);
      for (final c in ['\r', '\t', '\u0085', '\u2028']) {
        expect(isShownText('a${c}b', lineFeed: true), isFalse);
      }
    });
  });

  group('notBuilt', () {
    test('a reason the core refuses is made one it takes: 200 bytes, no rule 8 character', () {
      final long = notBuilt('가' * 150).reason; // 3 bytes each
      expect(long, '가' * 66);
      expect(notBuilt('one\ntwo\u202Ethree\u2060').reason, 'one two three ');
      expect(notBuilt('Insufficient balance.').reason, 'Insufficient balance.');
    });
  });

  group('answerForSend (§6.3)', () {
    test('broadcast with its id', () {
      final a = answerForSend(SendEnd.broadcast, txid: explorer);
      expect(a, isA<Broadcast>());
      expect(hexOf((a as Broadcast).txid), explorer);
    });
    test('a broadcast whose id is unreadable is in doubt, not sent', () {
      expect(answerForSend(SendEnd.broadcast, txid: null), isA<BuiltUnsent>());
      final a = answerForSend(SendEnd.broadcast, txid: 'nope') as BuiltUnsent;
      expect(a.txid, isNull);
    });
    test('stored, not sent, carries its id', () {
      final a = answerForSend(SendEnd.storedNotSent, txid: explorer, reason: 'x') as BuiltUnsent;
      expect(hexOf(a.txid!), explorer);
    });
    test('only a stop before signing is notBuilt', () {
      expect(answerForSend(SendEnd.beforeSigning, reason: 'Insufficient balance'), isA<NotBuilt>());
    });
    test('reasons are cut to 200 bytes on a character boundary', () {
      final a = answerForSend(SendEnd.beforeSigning, reason: 'é' * 150) as NotBuilt;
      expect(a.reason.length, 100); // 2 bytes each
    });
  });

  group('records', () {
    test('every answer round-trips through its record', () {
      final id = Uint8List(16)..[0] = 7;
      final answers = <Answer>[
        Broadcast(txidBytes(explorer)!),
        const Declined('no'),
        const NotBuilt('funds'),
        BuiltUnsent(txid: txidBytes(explorer), reason: 'timeout'),
        const BuiltUnsent(),
      ];
      for (final a in answers) {
        final all = RequestRecords({hexOf(id): recordFor(a)});
        final back = RequestRecords.decode(all.encode())[id]!;
        final again = answerFromRecord(back);
        expect(again.runtimeType, a.runtimeType);
      }
    });
    test('a request left signing is answered builtUnsent with no id', () {
      final a = answerFromRecord(const RequestRecord(RecordState.signing));
      expect(a, isA<BuiltUnsent>());
      expect((a as BuiltUnsent).txid, isNull);
    });
    test('a blob of another version is refused, not read as empty', () {
      expect(() => RequestRecords.decode('{"v":2,"r":{}}'), throwsFormatException);
      expect(() => RequestRecords.decode('junk'), throwsFormatException);
    });
  });

  group('requestReport (§6.4)', () {
    Future<Map<String, HistoryTx>> h(Map<String, HistoryTx> m) async => m;
    const mined = HistoryTx(minedHeight: 120, expired: false, balanceDelta: -3000);
    const waiting = HistoryTx(minedHeight: 0, expired: false, balanceDelta: -3000);
    const expired = HistoryTx(minedHeight: 0, expired: true, balanceDelta: -3000);
    const sent = RequestRecord(RecordState.broadcast, txid: explorer);
    const unsent = RequestRecord(RecordState.builtUnsent, txid: explorer);

    test('no record: unknown', () async {
      expect((await requestReport(null, () => h({}))).state, RequestState.unknown);
    });
    test('declined and notBuilt are said without reading history', () async {
      Future<Map<String, HistoryTx>> boom() async => throw StateError('unread');
      expect((await requestReport(const RequestRecord(RecordState.declined), boom)).state,
          RequestState.declined);
      expect((await requestReport(const RequestRecord(RecordState.notBuilt), boom)).state,
          RequestState.notBuilt);
    });
    test('signing: builtUnsent, no id', () async {
      final r = await requestReport(const RequestRecord(RecordState.signing), () => h({}));
      expect(r.state, RequestState.builtUnsent);
      expect(r.txid, isNull);
    });
    test('mined, with height', () async {
      final r = await requestReport(sent, () => h({explorer: mined}));
      expect((r.state, r.height, hexOf(r.txid!)), (RequestState.mined, 120, explorer));
    });
    test('expired', () async {
      expect((await requestReport(sent, () => h({explorer: expired}))).state, RequestState.expired);
    });
    test('waiting: broadcast only when the broadcast was recorded', () async {
      expect((await requestReport(sent, () => h({explorer: waiting}))).state, RequestState.broadcast);
      expect((await requestReport(unsent, () => h({explorer: waiting}))).state, RequestState.builtUnsent);
    });
    test('not in history: builtUnsent with the id', () async {
      final r = await requestReport(sent, () => h({}));
      expect((r.state, hexOf(r.txid!)), (RequestState.builtUnsent, explorer));
    });
    test('a history that cannot be read throws (the connector answers in doubt)', () async {
      await expectLater(requestReport(sent, () async => throw StateError('db')), throwsStateError);
    });
  });

  group('txReports (§6.5)', () {
    final id = txidBytes(explorer)!;
    final other = Uint8List(32)..[0] = 1;
    test('not scanned to the tip: unread for every id, never absent', () {
      final r = txReports([id, other], fullyScanned: false, admitted: {explorer, hexOf(other)}, history: {
        explorer: const HistoryTx(minedHeight: 5, expired: false, balanceDelta: 10),
      });
      expect(r.map((t) => t.state), [TxState.unread, TxState.unread]);
    });
    test('scanned: absent, mined with what it brought', () {
      final r = txReports([id, other], fullyScanned: true, admitted: {explorer, hexOf(other)}, history: {
        explorer: const HistoryTx(minedHeight: 5, expired: false, balanceDelta: 10),
      });
      expect(r.map((t) => t.state), [TxState.mined, TxState.absent]);
      expect((r[0].height, r[0].receivedZat, r[1].receivedZat), (5, 10, 0));
    });
    test('a send of ours brings nothing; waiting and expired', () {
      expect(txReports([id], fullyScanned: true, admitted: {explorer}, history: {
        explorer: const HistoryTx(minedHeight: 0, expired: false, balanceDelta: -10),
      }).single, isA<TxReport>().having((t) => (t.state, t.receivedZat), 's', (TxState.waiting, 0)));
      expect(txReports([id], fullyScanned: true, admitted: {explorer}, history: {
        explorer: const HistoryTx(minedHeight: 0, expired: true, balanceDelta: 4),
      }).single.state, TxState.expired);
    });
    test('an id over the day\'s limit is unread, in our history or not', () {
      final r = txReports([id, other], fullyScanned: true, admitted: {}, history: {
        explorer: const HistoryTx(minedHeight: 5, expired: false, balanceDelta: 10),
      });
      expect(r.map((t) => (t.state, t.height, t.receivedZat)), [(TxState.unread, 0, 0), (TxState.unread, 0, 0)]);
    });
  });

  group('TxQueryBudget (§8)', () {
    List<String> ids(int from, int n) => [for (var i = from; i < from + n; i++) 'id$i'];
    const day = 86400;
    test('200 new ids a day; the 201st waits, also within one query', () {
      final b = TxQueryBudget();
      expect(b.admit(ids(0, 90), 1000).length, 90);
      expect(b.admit(ids(90, 90), 1000).length, 90);
      expect(b.admit(ids(180, 90), 1000), ids(180, 20).toSet());
      expect(b.admit(['new'], 1000 + day - 1), isEmpty);
      expect(b.admit(['new'], 1000 + day), {'new'});
    });
    test('an id already asked about is answered again when the limit is reached', () {
      final b = TxQueryBudget()..admit(ids(0, 200), 1000);
      expect(b.admit(['id7', 'new', 'id199'], 5000), {'id7', 'id199'});
    });
    test('asking again does not extend an id\'s day, nor count twice', () {
      final b = TxQueryBudget();
      b.admit(['a', 'a'], 1000);
      b.admit(['a'], 1000 + day - 1);
      expect(b.admit(ids(0, 200), 1000 + day - 1).length, 199);
      expect(b.admit(['new'], 1000 + day), {'new'});
    });
    test('a clock set back neither refills it nor holds it longer than a day', () {
      final b = TxQueryBudget()..admit(ids(0, 200), 1000 + 5 * day);
      expect(b.admit(['new'], 1000), isEmpty);
      expect(b.admit(['new'], 1000 + day), {'new'});
    });
  });
}
