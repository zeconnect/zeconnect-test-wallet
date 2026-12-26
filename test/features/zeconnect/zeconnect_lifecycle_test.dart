// How a connected app's request ends (zeconnect CONNECT §5.4, §6.3, §6.4, §6.7;
// SWAP §2), for a payment and for a swap alike: over the real core and a real
// mailbox, with the package's TestApp as the app and the wallet's scanned
// state set by the test:
//
//   fvm flutter test test/features/zeconnect/zeconnect_lifecycle_test.dart \
//     --dart-define=VIZOR_ZECONNECT=true --dart-define=ZC=<zeconnect checkout>
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:zcash_wallet/src/features/swap/models/swap_deposit_broadcast_result.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_hub.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_logic.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_native.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_store.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_swap.dart';
import 'package:zeconnect_wallet/testing.dart';
import 'package:zeconnect_wallet/zeconnect_wallet.dart' hide PreparedSwap;

import 'support/rig.dart';
import 'support/signing.dart';
import 'support/swap_fakes.dart';

const zc = String.fromEnvironment('ZC');
// The directory listens on port, its Oblivious HTTP relay on port + 1.
const port = 18781;
const limit = Timeout(Duration(minutes: 2));
final _none = '0' * 64;
final _paid = Broadcast(txidBytes(explorer)!);
final _isPaid = isA<Broadcast>().having((b) => hexOf(b.txid), 'txid', explorer);

void main() {
  if (zc.isEmpty) {
    test('over the core and a mailbox', () {}, skip: 'needs --dart-define=ZC=<zeconnect checkout>');
    return;
  }
  TestMailbox? server;
  setUpAll(() async {
    loadZeconnectLibrary(hostLibraryPath: '$zc/ffi/target/debug/libzeconnect_ffi.dylib');
    markZeconnectLoadedForTest();
    HttpOverrides.global = null;
    server = await startTestMailbox('$zc/mailbox/target/debug/zeconnect-mailbox', port);
  });
  tearDownAll(() => server?.kill());
  Future<Rig> paired() => Rig.paired(server!.route);

  /// [body] for a payment and for a swap.
  void both(String name, Future<void> Function(bool swap) body) {
    for (final swap in [false, true]) {
      test('${swap ? 'swap' : 'payment'}: $name', () => body(swap), timeout: limit);
    }
  }

  SwapDeposit? depositOf(bool swap) => swap ? swapDeposit : null;

  test('the wallet declares lifecycle, and the pairing is confirmed to the app', () async {
    final rig = await paired();
    expect(rig.app.wallet!.lifecycle, isTrue);
    expect(rig.app.session!.info().walletConfirmed, isFalse);
    await rig.app.nextEvent(tries: 5);
    expect(rig.app.session!.info().walletConfirmed, isTrue);
    expect((rig.hub.accountUuid, rig.secrets.m[kZeconnectAccountKey]), ('acct-1', 'acct-1'));
    // Asked again, the pairing keeps the account it has.
    expect(await rig.hub.confirm('acct-2'), isA<Refused<HandoffReturn?>>());
    expect((rig.hub.accountUuid, rig.secrets.m[kZeconnectAccountKey]), ('acct-1', 'acct-1'));
  }, timeout: limit);

  group('a request that ends before it is approved', () {
    both('expired, it is answered not built with that reason, and recorded so', (swap) async {
      final rig = await paired();
      final r = await rig.receive(swap: swap, expires: unixNow() + 2);
      final other = await rig.receive(swap: swap, zat: 7);
      expect(rig.hub.signingBar(r.requestId), isNull);
      await Future<void>.delayed(const Duration(seconds: 4));
      expect(rig.hub.signingBar(r.requestId), SigningBar.expired);
      expect(rig.hub.requests.length + rig.hub.swapRequests.length, 1);
      expect(rig.hub.nextUnsurfaced, isNotNull);
      final got = await rig.result();
      expect((got.$1, got.$2, got.$6), (ResultStatus.notBuilt, requestExpiredReason, r.requestIdHex));
      expect((await rig.record(r))!.state, RecordState.notBuilt);
      expect((await rig.status(r)).state, RequestState.notBuilt);
      expect(rig.hub.signingBar(other.requestId), isNull);
    });

    both('withdrawn, it is answered not built with that reason, and recorded so', (swap) async {
      final rig = await paired();
      final r = await rig.receive(swap: swap);
      await rig.app.withdraw(r.requestId);
      await rig.pollUntil(() => rig.hub.signingBar(r.requestId) == SigningBar.withdrawn);
      final got = await rig.result();
      expect((got.$1, got.$2), (ResultStatus.notBuilt, requestWithdrawnReason));
      expect((await rig.record(r))!.state, RecordState.notBuilt);
    });

    both('with records that cannot be read, the app hears in doubt, never not built', (swap) async {
      final rig = await paired();
      final r = await rig.receive(swap: swap);
      await rig.restart(open: false);
      rig.secrets.refused.add(kZeconnectRecordsKey);
      await expectLater(rig.hub.ensureOpen(), throwsStateError);
      await rig.app.withdraw(r.requestId);
      await rig.pollUntil(() => rig.hub.signingBar(r.requestId) != null);
      if (swap) {
        // A swap in doubt needs its deposit: it waits for the records.
        expect(rig.hub.connector!.signingBar(r.requestId), SigningBar.withdrawn);
        expect(await rig.app.nextEvent(tries: 5), isNull);
        rig.secrets.refused.clear();
        expect((await rig.result()).$1, ResultStatus.notBuilt);
      } else {
        expect((await rig.result()).$1, ResultStatus.builtUnsent);
      }
      // The next open reads them.
      rig.secrets.refused.clear();
      await rig.hub.ensureOpen();
    });

    both('answered before the records were read, it is answered from its record', (swap) async {
      final rig = await paired();
      final r = await rig.receive(swap: swap);
      await rig.hub.records.put(
          r.requestId, RequestRecord(RecordState.broadcast, txid: explorer, deposit: depositOf(swap)));
      await rig.restart(open: false);
      rig.secrets.refused.add(kZeconnectRecordsKey);
      await expectLater(rig.hub.ensureOpen(), throwsStateError);
      rig.secrets.refused.clear();
      expect(
          swap
              ? await rig.hub.answerSwap(r.requestId, const Declined())
              : await rig.hub.answer(r.requestId, const Declined()),
          isA<Done<void>>());
      final got = await rig.result();
      expect((got.$1, got.$3), (ResultStatus.broadcast, explorer));
      expect((await rig.record(r))!.state, RecordState.broadcast);
    });

    both('being signed, neither its end time nor a withdrawal ends it', (swap) async {
      final rig = await paired();
      final r = await rig.receive(swap: swap, expires: unixNow() + 3);
      final signed = Completer<Answer>();
      final paying = payWith(rig.hub, r, (_) => signed.future, deposit: depositOf(swap));
      await rig.pollUntil(() => rig.hub.signingBar(r.requestId) == SigningBar.begun);
      await rig.app.withdraw(r.requestId);
      await Future<void>.delayed(const Duration(seconds: 4));
      await rig.pollUntil(() async => (await rig.status(r)).state == RequestState.builtUnsent);
      expect(rig.hub.holds(r.requestIdHex), isTrue);
      expect(rig.hub.nextUnsurfaced, isNull);
      signed.complete(_paid);
      expect((await paying).answer, _isPaid);
      final got = await rig.result();
      expect((got.$1, got.$3), (ResultStatus.broadcast, explorer));
    });
  });

  group('the gate before signing', () {
    both('signing begins after the record and the mark are both stored', (swap) async {
      final rig = await paired();
      final r = await rig.receive(swap: swap);
      RequestRecord? record;
      Object? saved;
      final end = await payWith(rig.hub, r, (window) async {
        record = await rig.record(r);
        saved = rig.secrets.m[kZeconnectConnectorKey];
        expect(rig.hub.signingBar(r.requestId), SigningBar.begun);
        expect((window.from, window.until), (1000, 1340));
        return _paid;
      }, deposit: depositOf(swap));
      expect(record!.state, RecordState.signing);
      expect(record!.window!.outputs, outputsOf(r, swapDeposit));
      expect(record!.deposit?.depositAddress, swap ? depositAddress : null);
      expect(saved, isNotNull);
      expect(end.answer, _isPaid);
      expect(end.told, isTrue);
    });

    for (final (how, bar, reason) in [
      ('expires', SigningBar.expired, requestExpiredReason),
      ('is withdrawn', SigningBar.withdrawn, requestWithdrawnReason),
      ('ends with the pairing', SigningBar.ended, null),
    ]) {
      both('nothing is signed when it $how while its record is written', (swap) async {
        final rig = await paired();
        final r = await rig.receive(swap: swap, expires: unixNow() + (bar == SigningBar.expired ? 3 : 600));
        var signed = 0, released = 0, wrote = false;
        rig.secrets.onWrite = (key, value) async {
          if (key != kZeconnectRecordsKey || wrote) return;
          wrote = true;
          expect(RequestRecords.decode(value)[r.requestId]!.state, RecordState.signing);
          switch (bar) {
            case SigningBar.expired:
              await Future<void>.delayed(const Duration(seconds: 5));
            case SigningBar.withdrawn:
              await rig.app.withdraw(r.requestId);
              unawaited(rig.hub.connector!.poll());
              await Future<void>.delayed(const Duration(milliseconds: 500));
            default:
              await rig.app.revoke();
              unawaited(rig.hub.connector!.poll());
              await Future<void>.delayed(const Duration(milliseconds: 500));
          }
        };
        final end = await payWith(rig.hub, r, (_) async {
          signed++;
          return _paid;
        }, deposit: depositOf(swap), release: () async => released++);
        expect((end.answer, end.bar), (null, bar));
        expect((signed, released, wrote), (0, 1, true));
        // The records of a pairing go with it.
        expect((await rig.record(r))?.state, bar == SigningBar.ended ? null : RecordState.notBuilt);
        if (reason != null) {
          final got = await rig.result();
          expect((got.$1, got.$2, got.$3), (ResultStatus.notBuilt, reason, _none));
        }
        expect(await rig.app.nextEvent(tries: 5), isNull, reason: 'one answer, or none after a Revoke');
      });
    }

    both('signing that began while its record is written keeps that record', (swap) async {
      final rig = await paired();
      final r = await rig.receive(swap: swap);
      var signed = 0, released = 0;
      Outcome<void>? begun;
      rig.secrets.onWrite = (key, _) async {
        if (key == kZeconnectRecordsKey) begun ??= await rig.hub.connector!.markSigning(r.requestId);
      };
      final end = await payWith(rig.hub, r, (_) async {
        signed++;
        return _paid;
      }, deposit: depositOf(swap), release: () async => released++);
      expect(begun, isA<Done<void>>());
      expect((signed, released, end.answer, end.bar), (0, 1, null, SigningBar.begun));
      expect((await rig.record(r))!.state, RecordState.signing);
      expect((await rig.status(r)).state, RequestState.builtUnsent);
      expect(await rig.app.nextEvent(tries: 5), isNull);
    });

    both('a request is signed once: approved again, it is answered from its record', (swap) async {
      final rig = await paired();
      final r = await rig.receive(swap: swap);
      var signed = 0;
      final hold = Completer<Answer>();
      Future<PayEnd> pay() => payWith(rig.hub, r, (_) {
        signed++;
        return hold.future;
      }, deposit: depositOf(swap));
      final first = pay(), second = pay();
      await rig.pollUntil(() => signed > 0);
      // Nor can it be answered otherwise meanwhile.
      final answered = swap
          ? await rig.hub.answerSwap(r.requestId, const Declined())
          : await rig.hub.answer(r.requestId, const Declined());
      expect((answered as Refused).cause, isA<SigningRefused>());
      hold.complete(_paid);
      expect([(await first).answer, (await second).answer], [_isPaid, _isPaid]);
      expect((await rig.record(r))!.txid, explorer);
      final third = await pay();
      expect(hexOf((third.answer! as Broadcast).txid), explorer);
      expect(signed, 1);
      expect((await rig.record(r))!.state, RecordState.broadcast);
    });

    both('approved before the records were read, it is answered from its record', (swap) async {
      final rig = await paired();
      final r = await rig.receive(swap: swap);
      await rig.hub.records.put(
          r.requestId, RequestRecord(RecordState.broadcast, txid: explorer, deposit: depositOf(swap)));
      await rig.restart(open: false);
      rig.secrets.refused.add(kZeconnectRecordsKey);
      await expectLater(rig.hub.ensureOpen(), throwsStateError);
      rig.secrets.refused.clear();
      var signed = 0;
      await payWith(rig.hub, r, (_) async {
        signed++;
        return const NotBuilt('not reached');
      }, deposit: depositOf(swap));
      expect(signed, 0);
      expect((await rig.record(r))!.state, RecordState.broadcast);
      final got = await rig.result();
      expect((got.$1, got.$3), (ResultStatus.broadcast, explorer));
    });

    both('a request answered while it was reviewed keeps that answer', (swap) async {
      final rig = await paired();
      final r = await rig.receive(swap: swap);
      await rig.hub.records.put(r.requestId, const RequestRecord(RecordState.declined));
      await rig.restart(edit: (_) {}, open: false);
      await rig.hub.ensureOpen();
      expect((await rig.result()).$1, ResultStatus.declined);
      var signed = 0;
      await payWith(rig.hub, r, (_) async {
        signed++;
        return _paid;
      }, deposit: depositOf(swap));
      expect(signed, 0);
      expect((await rig.record(r))!.state, RecordState.declined);
    });

    both('signing that began before, with its record lost, is never signed again', (swap) async {
      final rig = await paired();
      final r = await rig.receive(swap: swap);
      await rig.restart(edit: (saved) {
        ((saved[swap ? 'swapRequests' : 'requests'] as List).single as Map)['signing'] = true;
      }, open: false);
      rig.secrets.refused.add(kZeconnectRecordsKey);
      await expectLater(rig.hub.ensureOpen(), throwsStateError);
      expect(rig.hub.signingBar(r.requestId), SigningBar.begun);
      rig.secrets.refused.clear();
      var signed = 0;
      final end = await payWith(rig.hub, r, (_) async {
        signed++;
        return _paid;
      }, deposit: depositOf(swap));
      expect(signed, 0);
      if (swap) {
        expect((end.answer, end.bar, end.told), (null, null, false));
        expect(await rig.record(r), isNull);
        // Ending the pairing tells the app its deposit is not known.
        await rig.hub.disconnect();
        final got = await rig.result();
        expect((got.$1, got.$4), (ResultStatus.builtUnsent, unknownSwapDeposit.depositAddress));
      } else {
        expect(end.answer, isA<BuiltUnsent>());
        expect((await rig.result()).$1, ResultStatus.builtUnsent);
      }
    });

    for (final (why, scanned, expiry, passes) in [
      ('the height a transaction expires at is not known', 1000, null, false),
      ('that height is the scanned one', 1000, 1000, false),
      ('that height is below the scanned one', 1000, 999, false),
      ('that height is one above the scanned one', 1000, 1001, true),
    ]) {
      both('${passes ? 'it is signed' : 'nothing is signed'} when $why', (swap) async {
        final rig = await paired();
        final r = await rig.receive(swap: swap);
        rig.ledger
          ..scanned = scanned
          ..expiry = expiry;
        var signed = 0, released = 0;
        final end = await payWith(rig.hub, r, (_) async {
          signed++;
          return _paid;
        }, deposit: depositOf(swap), release: () async => released++);
        expect((signed, released), passes ? (1, 0) : (0, 1));
        expect(end.answer, passes ? _isPaid : isA<NotBuilt>());
        expect((await rig.result()).$1, passes ? ResultStatus.broadcast : ResultStatus.notBuilt);
      });
    }

    both('nothing is signed when its record cannot be stored', (swap) async {
      final rig = await paired();
      final r = await rig.receive(swap: swap);
      rig.secrets.refused.add(kZeconnectRecordsKey);
      var signed = 0;
      final end = await payWith(rig.hub, r, (_) async {
        signed++;
        return _paid;
      }, deposit: depositOf(swap));
      expect((signed, end.told), (0, true));
      expect(end.answer, isA<NotBuilt>());
      expect((await rig.result()).$1, ResultStatus.notBuilt);
      // This process still knows it.
      expect((await rig.status(r)).state, RequestState.notBuilt);
    });

    both('nothing is signed when the mark cannot be stored', (swap) async {
      final rig = await paired();
      final r = await rig.receive(swap: swap);
      rig.secrets.onWrite = (key, _) async {
        if (key == kZeconnectConnectorKey) throw StateError('full');
      };
      var signed = 0;
      final end = await payWith(rig.hub, r, (_) async {
        signed++;
        return _paid;
      }, deposit: depositOf(swap));
      expect(signed, 0);
      expect(end.answer, isA<NotBuilt>());
      expect((await rig.record(r))!.state, RecordState.notBuilt);
    });
  });

  group('a doubt about a signing', () {
    /// A request whose process died while it was being signed, and Vizor
    /// started again: the app has heard in doubt.
    Future<(Rig, PendingRequest)> inDoubt(bool swap) async {
      final rig = await paired();
      final r = await rig.receive(swap: swap);
      await leaveSigning(rig.hub, r, deposit: depositOf(swap));
      await rig.restart();
      expect((await rig.result()).$1, ResultStatus.builtUnsent);
      return (rig, r);
    }

    both('stays until the wallet is scanned past the last height it could be mined at', (swap) async {
      final (rig, r) = await inDoubt(swap);
      rig.ledger.scanned = 1340;
      expect((await rig.status(r)).state, RequestState.builtUnsent);
      expect(rig.ledger.asked, isEmpty);
      rig.ledger.scanned = 1341;
      expect((await rig.status(r)).state, RequestState.notBuilt);
      final (account, outputs, above) = rig.ledger.asked.single;
      expect((account, above), ('acct-1', 1000));
      expect(outputs, outputsOf(r, swapDeposit));
      // Settled for good, and across a restart.
      rig.ledger.mined = [(txid: explorer, height: 1100)];
      expect((await rig.status(r)).state, RequestState.notBuilt);
      await rig.restart();
      expect((await rig.status(r)).state, RequestState.notBuilt);
    });

    both('ends as mined when the wallet finds the payment', (swap) async {
      final (rig, r) = await inDoubt(swap);
      rig.ledger
        ..scanned = 1400
        ..mined = [(txid: explorer, height: 1100)]
        ..transactions = {explorer: const HistoryTx(minedHeight: 1100, expired: false, balanceDelta: -115000)};
      final s = await rig.status(r);
      expect((s.state, s.height, hexOf(s.txid)), (RequestState.mined, 1100, explorer));
      expect(s.swap?.depositAddress, swap ? depositAddress : null);
      expect((await rig.record(r))!.txid, explorer);
    });

    both('is not settled by a transaction another request owns, nor by one it cannot read', (swap) async {
      final (rig, r) = await inDoubt(swap);
      final other = await rig.receive(swap: swap, zat: 9);
      expect((await payWith(rig.hub, other, (_) async => _paid, deposit: depositOf(swap))).answer, _isPaid);
      await rig.result();
      rig.ledger
        ..scanned = 1400
        ..mined = [(txid: explorer, height: 1100)]
        ..unreadable = StateError('outputs unknown');
      expect((await rig.status(r)).state, RequestState.builtUnsent);
      expect((await rig.record(r))!.inDoubt, isTrue);
      rig.ledger.unreadable = null;
      expect((await rig.status(r)).state, RequestState.notBuilt);
    });

    both('is not settled while the signing still runs, and its broadcast stands', (swap) async {
      final rig = await paired();
      final r = await rig.receive(swap: swap);
      final slow = Completer<Answer>();
      final paying = payWith(rig.hub, r, (_) => slow.future, deposit: depositOf(swap));
      await rig.pollUntil(() => rig.hub.signingBar(r.requestId) == SigningBar.begun);
      rig.ledger.scanned = 5000;
      expect((await rig.status(r)).state, RequestState.builtUnsent);
      expect((await rig.record(r))!.state, RecordState.signing);
      slow.complete(_paid);
      expect((await paying).answer, _isPaid);
      expect((await rig.result()).$1, ResultStatus.broadcast);
      expect((await rig.record(r))!.txid, explorer);
    });
  });

  group('a swap', () {
    const sent = SwapDepositBroadcastResult(txHash: explorer, status: SwapDepositBroadcastStatus.broadcasted);

    Future<PreparedSwap> prepare(Rig rig, SwapPayDeps d) async {
      final r = await rig.receive(swap: true) as IncomingSwapRequest;
      final (p, why) = await prepareSwap(deps: d, accountUuid: rig.hub.accountUuid, request: r);
      expect(why, isNull);
      return p!;
    }

    test('its result and its status carry the same deposit and quoted amount', () async {
      final rig = await paired();
      final d = deps(OneClick(), Sender(result: sent));
      final p = await prepare(rig, d);
      expect((await paySwapAndAnswer(deps: d, hub: rig.hub, p: p)).answer, isA<Broadcast>());
      final got = await rig.result();
      expect((got.$1, got.$4, got.$5), (ResultStatus.broadcast, depositAddress, '60'));
      rig.ledger.transactions = {
        explorer: const HistoryTx(minedHeight: 0, expired: false, balanceDelta: -150015000),
      };
      final s = await rig.status(p.request);
      expect(s.state, RequestState.broadcast);
      expect(
        (s.swap!.provider, s.swap!.depositAddress, s.swap!.depositMemo, s.swap!.reference, s.swap!.quoted),
        ('near-intents', depositAddress, '', 'corr-1', '60'),
      );
      // Also after a restart.
      await rig.restart();
      expect((await rig.status(p.request)).swap!.quoted, '60');
    }, timeout: limit);

    for (final (why, expiry, passes) in [
      ('is within the recorded height', 1340, true),
      ('is above the recorded height', 1341, false),
      ('is not known', null, false),
    ]) {
      test('its deposit is ${passes ? 'signed' : 'not signed'} when the expiry it is proposed with $why', () async {
        final rig = await paired();
        final s = Sender(result: sent, proposing: () async => rig.ledger.expiry = expiry);
        final d = deps(OneClick(), s);
        final end = await paySwapAndAnswer(deps: d, hub: rig.hub, p: await prepare(rig, d));
        expect(s.sent, hasLength(passes ? 1 : 0));
        expect(end.answer, passes ? isA<Broadcast>() : isA<NotBuilt>());
        expect((await rig.result()).$1, passes ? ResultStatus.broadcast : ResultStatus.notBuilt);
      }, timeout: limit);
    }
  });

  group('a payment still running', () {
    for (final erase in [false, true]) {
      both('when the ${erase ? 'wallet is erased' : 'app is disconnected'} leaves no record behind', (swap) async {
        final rig = await paired();
        final r = await rig.receive(swap: swap);
        final signed = Completer<Answer>();
        final paying = payWith(rig.hub, r, (_) => signed.future, deposit: depositOf(swap));
        await rig.pollUntil(() => rig.hub.signingBar(r.requestId) == SigningBar.begun);
        await (erase ? rig.hub.endForErase() : rig.hub.disconnect());
        expect((await rig.result()).$1, ResultStatus.builtUnsent);
        signed.complete(_paid);
        final end = await paying;
        expect(end.answer, _isPaid);
        expect(end.told, isFalse);
        expect(await rig.record(r), isNull);
        expect(rig.secrets.m.keys, isNot(contains(kZeconnectRecordsKey)));
      });
    }

    both('is not answered by an open that reads the records meanwhile', (swap) async {
      final rig = await paired();
      final r = await rig.receive(swap: swap);
      await rig.restart(open: false);
      rig.secrets.refused.add(kZeconnectRecordsKey);
      await expectLater(rig.hub.ensureOpen(), throwsStateError);
      rig.secrets.refused.clear();
      final signed = Completer<Answer>();
      final paying = payWith(rig.hub, r, (_) => signed.future, deposit: depositOf(swap));
      await rig.pollUntil(() => rig.hub.signingBar(r.requestId) == SigningBar.begun);
      await rig.hub.ensureOpen();
      expect(await rig.app.nextEvent(tries: 5), isNull);
      expect(rig.hub.holds(r.requestIdHex), isTrue);
      signed.complete(_paid);
      expect((await paying).answer, _isPaid);
      final got = await rig.result();
      expect((got.$1, got.$3), (ResultStatus.broadcast, explorer));
    });
  });

  both('whose signing began and whose record is gone after a restart is never answered declined', (swap) async {
    final rig = await paired();
    final r = await rig.receive(swap: swap);
    unawaited(payWith(rig.hub, r, (_) => Completer<Answer>().future, deposit: depositOf(swap)));
    await rig.pollUntil(() => rig.hub.signingBar(r.requestId) == SigningBar.begun);
    rig.secrets.m.remove(kZeconnectRecordsKey);
    await rig.restart();
    expect(rig.hub.requests.length + rig.hub.swapRequests.length, 0);
    if (swap) {
      for (final a in const [Declined(), NotBuilt('no')]) {
        final o = await rig.hub.answerSwap(r.requestId, a);
        expect(o, isA<Refused<void>>().having((o) => (o.cause as SigningRefused).bar, 'bar', SigningBar.begun));
      }
      expect(await rig.record(r), isNull);
      expect(await rig.app.nextEvent(tries: 5), isNull);
      await rig.hub.disconnect();
    }
    expect((await rig.result()).$1, ResultStatus.builtUnsent);
  });

  test('an erase tries once more to tell the app when the network fails once', () async {
    final rig = await paired();
    final r = await rig.receive(swap: false);
    rig.hub.pause();
    rig.network.failures = 1;
    await rig.hub.endForErase();
    final got = (await rig.app.nextEvent(tries: 100))! as EventPaymentResult;
    expect((hexOf(got.result.requestId), got.result.status, got.result.reason),
        (r.requestIdHex, ResultStatus.notBuilt, disconnectedReason));
    expect(await rig.app.nextEvent(tries: 100), isA<EventRevoked>());
    expect(rig.secrets.m, isEmpty);
  }, timeout: limit);

  group('what is stored of a pairing', () {
    const kept = RequestRecords.unsignedKept;
    const declined = RequestRecord(RecordState.declined);
    String wide(int n) => n.toRadixString(16).padLeft(32, '0');
    final stored = [kZeconnectAccountKey, kZeconnectRecordsKey, kZeconnectTxQueriesKey];

    /// Paired, with one request declined and one id asked about.
    Future<(Rig, PendingRequest)> used() async {
      final rig = await paired();
      final r = await rig.receive(swap: false);
      await rig.hub.answer(r.requestId, const Declined());
      await rig.hub.txQueries.admit([explorer], unixNow());
      expect(rig.secrets.m.keys, containsAll(stored));
      return (rig, r);
    }

    Future<void> expectGone(Rig rig) async {
      for (var i = 0; i < 50 && stored.any(rig.secrets.m.containsKey); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(rig.secrets.m, isEmpty);
      expect(rig.hub.accountUuid, isNull);
    }

    test('goes when the app ends the pairing', () async {
      final (rig, _) = await used();
      await rig.app.revoke();
      await rig.pollUntil(() => !rig.hub.paired);
      await expectGone(rig);
      expect(rig.hub.endedByApp, isTrue);
    }, timeout: limit);

    test('goes at the next open when the process died after the end', () async {
      for (final left in [stored, [kZeconnectRecordsKey], [kZeconnectAccountKey]]) {
        final (rig, _) = await used();
        final before = {...rig.secrets.m};
        await rig.hub.disconnect();
        expect(rig.secrets.m, isEmpty);
        for (final key in left) {
          rig.secrets.m[key] = before[key]!;
        }
        await rig.restart();
        await expectGone(rig);
      }
    }, timeout: limit);

    test('goes once the store takes the delete it refused', () async {
      final (rig, _) = await used();
      final before = {...rig.secrets.m};
      await rig.hub.disconnect();
      rig.secrets.m[kZeconnectRecordsKey] = before[kZeconnectRecordsKey]!;
      rig.secrets.refusesDelete = true;
      await rig.restart();
      expect(rig.secrets.m.keys, [kZeconnectRecordsKey]);
      rig.secrets.refusesDelete = false;
      await rig.hub.openForRequests();
      await expectGone(rig);
    }, timeout: limit);

    test('stays while a restart opens the pairing again, and while it cannot be read', () async {
      final (rig, r) = await used();
      await rig.restart();
      expect((rig.hub.paired, rig.hub.accountUuid), (true, 'acct-1'));
      expect((await rig.record(r))!.state, RecordState.declined);
      final saved = {...rig.secrets.m};
      for (final damaged in ['', 'not base64', 'e30=']) {
        rig.secrets.m[kZeconnectConnectorKey] = damaged;
        await rig.restart();
        expect(rig.hub.unavailable?.kind, ZeconnectUnavailableKind.savedConnectionUnreadable, reason: damaged);
        expect(rig.secrets.m, {...saved, kZeconnectConnectorKey: damaged});
      }
      rig.secrets.m[kZeconnectConnectorKey] = saved[kZeconnectConnectorKey]!;
      rig.secrets.refused.add(kZeconnectConnectorKey);
      await rig.restart();
      expect(rig.hub.connector, isNull);
      rig.secrets.refused.clear();
      expect(rig.secrets.m, saved);
    }, timeout: limit);

    test('stays while the store refuses its end, and goes before another pairing is confirmed', () async {
      final (rig, r) = await used();
      final saved = {...rig.secrets.m};
      rig.secrets.onWrite = (key, _) async {
        if (key == kZeconnectConnectorKey) throw StateError('full');
      };
      expect(await rig.hub.disconnect(), isA<Refused<void>>());
      expect((rig.hub.paired, rig.hub.connector!.sessionHeld), (false, true));
      expect(rig.secrets.m, saved);
      // No other pairing gets as far as being confirmed meanwhile.
      final next = TestApp(server!.route, unixNow);
      addTearDown(next.close);
      expect(await rig.hub.pair(await next.offer()), isA<Done<String>>());
      expect(await rig.hub.connector!.poll(), isA<Refused<void>>());
      expect(rig.hub.connector!.phase, WalletPhase.handshaking);
      expect(rig.secrets.m, saved);
      rig.secrets.onWrite = null;
      await rig.pollUntil(() => rig.secrets.m.isEmpty);
      for (var i = 0; i < 100 && !await next.acceptMsg1(); i++) {
        await rig.hub.connector!.poll();
      }
      await rig.pollUntil(() => rig.hub.connector!.phase == WalletPhase.confirming);
      expect(await rig.hub.confirm('acct-2'), isA<Done<HandoffReturn?>>());
      expect((rig.hub.accountUuid, rig.secrets.m[kZeconnectAccountKey]), ('acct-2', 'acct-2'));
      expect(await rig.record(r), isNull);
    }, timeout: limit);

    test('goes before another pairing is confirmed, which waits while its records refuse the delete', () async {
      final (rig, r) = await used();
      rig.secrets.refused.add(kZeconnectRecordsKey);
      await expectLater(rig.hub.disconnect(), throwsStateError);
      final next = TestApp(server!.route, unixNow);
      addTearDown(next.close);
      expect(await rig.hub.pair(await next.offer()), isA<Done<String>>());
      for (var i = 0; i < 100 && !await next.acceptMsg1(); i++) {
        await rig.hub.connector!.poll();
      }
      await rig.pollUntil(() => rig.hub.connector!.phase == WalletPhase.confirming);
      await expectLater(rig.hub.confirm('acct-2'), throwsStateError);
      expect(rig.hub.connector!.phase, WalletPhase.confirming);
      expect(rig.secrets.m.containsKey(kZeconnectAccountKey), isFalse);
      rig.secrets.refused.clear();
      expect(await rig.hub.confirm('acct-2'), isA<Done<HandoffReturn?>>());
      expect((rig.hub.accountUuid, rig.secrets.m[kZeconnectAccountKey]), ('acct-2', 'acct-2'));
      expect((await rig.record(r), rig.secrets.m.containsKey(kZeconnectTxQueriesKey)), (null, false));
    }, timeout: limit);

    test('takes no answer whose record was still being looked for when the pairing ended', () async {
      final rig = await paired();
      final r = await rig.receive(swap: false);
      rig.secrets.refused.add(kZeconnectRecordsKey);
      await expectLater(rig.restart(), throwsStateError);
      rig.secrets.refused.clear();
      var ends = true;
      rig.secrets.onRead = (key) async {
        if (key != kZeconnectRecordsKey || !ends) return;
        ends = false;
        await rig.app.revoke();
        await rig.pollUntil(() => !rig.hub.paired);
      };
      expect(await rig.hub.answer(r.requestId, const Declined()), isA<Refused<void>>());
      expect(ends, isFalse);
      await expectGone(rig);
    }, timeout: limit);

    test('is bounded: the oldest never signed go, none that waits or may stand for a transaction', () async {
      final rig = await paired();
      final waits = await rig.receive(swap: false);
      final next = await rig.receive(swap: false, zat: 7);
      final window = SigningWindow(from: 1, until: 2, outputs: const [('a', 5)]);
      final old = {
        waits.requestIdHex: declined,
        's1': const RequestRecord(RecordState.broadcast, txid: explorer),
        's2': RequestRecord(RecordState.notBuilt, window: window),
        for (var i = 0; i < kept; i++) wide(i): declined,
      };
      rig.secrets.m[kZeconnectRecordsKey] = RequestRecords(old).encode();
      final held = rig.hub.recordedForTest..addAll(old);
      await rig.hub.answer(next.requestId, const Declined());
      for (final now in [(await rig.hub.records.load()).byId, held]) {
        expect(now.keys, containsAll([waits.requestIdHex, 's1', 's2', next.requestIdHex, wide(kept - 1)]));
        expect(now.keys, isNot(contains(wide(0))));
        expect(now.values.where((r) => r.neverSigned).length, kept + 1, reason: 'the one that waits is over it');
      }
    }, timeout: limit);

    both('takes nothing from a payment approved as the pairing ended', (swap) async {
      final rig = await paired();
      final r = await rig.receive(swap: swap);
      var signed = 0, released = 0;
      rig.ledger.onExpiry = () async {
        await rig.app.revoke();
        await rig.pollUntil(() => !rig.hub.paired);
        await expectGone(rig);
      };
      final end = await payWith(rig.hub, r, (_) async {
        signed++;
        return _paid;
      }, deposit: depositOf(swap), release: () async => released++);
      expect((end.bar, signed, released), (SigningBar.ended, 0, 1));
      expect(rig.secrets.m, isEmpty);
    });

    both('takes nothing from a payment that ends after the pairing', (swap) async {
      final rig = await paired();
      final r = await rig.receive(swap: swap);
      final signed = Completer<Answer>();
      final paying = payWith(rig.hub, r, (_) => signed.future, deposit: depositOf(swap));
      await rig.pollUntil(() => rig.hub.signingBar(r.requestId) == SigningBar.begun);
      await rig.app.revoke();
      await rig.pollUntil(() => !rig.hub.paired);
      signed.complete(_paid);
      final end = await paying;
      expect(end.answer, _isPaid);
      expect(end.told, isFalse);
      await expectGone(rig);
    });
  });

  both('any number of wakes: none is read while the person\'s approval is under way, and one after it', (swap) async {
    final rig = await paired();
    final r = await rig.receive(swap: swap);
    rig.hub.connector!.stop();
    await rig.hub.connector!.poll();
    late int atSend, later;
    late Uint8List next;
    final wakes = <Future<bool>>[];
    final paying = payWith(rig.hub, r, (_) async {
      atSend = rig.network.requests;
      next = await rig.app.request([PaymentSpec(address: orchardPayee, amountZat: 9, label: null)]);
      wakes.addAll([for (var i = 0; i < 200; i++) rig.hub.pollOnWake()]);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      later = rig.network.requests;
      return _paid;
    }, deposit: depositOf(swap));
    wakes.addAll([for (var i = 0; i < 200; i++) rig.hub.pollOnWake()]);
    final before = rig.network.requests;
    expect((await paying).answer, _isPaid);
    expect((atSend - before, later - atSend), (0, 0));
    expect(await Future.wait(wakes), everyElement(isTrue));
    // Not lost: with the timer stopped only the wake reads the request.
    for (var i = 0; i < 200 && !rig.hub.holds(hexOf(next)); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(rig.hub.holds(hexOf(next)), isTrue);
  });

  test('a disconnect that cannot be saved keeps the records and the account', () async {
    final rig = await paired();
    final r = await rig.receive(swap: false);
    await rig.hub.answer(r.requestId, const Declined());
    rig.secrets.onWrite = (key, _) async => throw StateError('full');
    rig.secrets.refusesDelete = true;
    expect(await rig.hub.disconnect(), isA<Refused<void>>());
    expect(rig.secrets.m.keys, containsAll([kZeconnectConnectorKey, kZeconnectAccountKey, kZeconnectRecordsKey]));
  }, timeout: limit);
}
