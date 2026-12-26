// Connect an app reading a handed-over offer (zeconnect CONNECT §2.1) over
// the real core and a real mailbox: a valid offer starts pairing with no
// tap and the screen shows the app's confirmation code; a refused handoff
// shows its reason and pairs nothing.
//
//   fvm flutter test test/features/zeconnect/zeconnect_handoff_screen_test.dart \
//     --dart-define=VIZOR_ZECONNECT=true --dart-define=ZC=<zeconnect checkout>
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zcash_wallet/src/core/config/rpc_endpoint_config.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_handoff.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_hub.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_native.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_screen.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_store.dart' show kZeconnectAccountKey;
import 'package:zcash_wallet/src/core/l10n/app_language.dart';
import 'package:zcash_wallet/src/providers/account_provider.dart';
import 'package:zcash_wallet/src/providers/rpc_endpoint_provider.dart';
import 'package:zeconnect_wallet/src/ffi/zeconnect_ffi.dart' as ffi;
import 'package:zeconnect_wallet/src/mailbox.dart' show Mailbox;
import 'package:zeconnect_wallet/testing.dart' show TestMailbox, startTestMailbox;
import 'package:zeconnect_wallet/zeconnect_wallet.dart';

import '../../support/direct_mailbox_client.dart';
import 'support/consent.dart';

const zc = String.fromEnvironment('ZC');
// The directory listens on port, its Oblivious HTTP relay on port + 1.
const port = 18761;

class _Rpc extends RpcEndpointNotifier {
  @override
  RpcEndpointConfig build() =>
      RpcEndpointConfig(networkName: 'test', lightwalletdUrl: 'https://rpc.example:443');
}

class _Accounts extends AccountNotifier {
  @override
  FutureOr<AccountState> build() => const AccountState(
    accounts: [AccountInfo(uuid: 'acct-1', name: 'Test', order: 0)],
    activeAccountUuid: 'acct-1',
  );
}

class _Secrets implements SecretStrings {
  final m = <String, String>{};

  /// A key whose next write fails.
  String? failsOnce;
  @override
  Future<String?> read(String key) async => m[key];
  @override
  Future<void> write(String key, String value) async {
    if (failsOnce == key) {
      failsOnce = null;
      throw StateError('keychain');
    }
    m[key] = value;
  }

  @override
  Future<void> delete(String key) async => m.remove(key);
}

void main() {
  TestMailbox? server;
  late _Secrets secrets;
  setUpAll(() async {
    if (zc.isEmpty) return;
    loadZeconnectLibrary(hostLibraryPath: '$zc/ffi/target/debug/libzeconnect_ffi.dylib');
    markZeconnectLoadedForTest();
    HttpOverrides.global = null; // the test binding answers every request 400
    server = await startTestMailbox('$zc/mailbox/target/debug/zeconnect-mailbox', port);
  });
  tearDownAll(() => server?.kill());

  Future<(ProviderContainer, ZeconnectHub)> pump(WidgetTester t,
      {ZeconnectHandoffChannel? channel}) async {
    HttpOverrides.global = null; // testWidgets answers every request 400
    final c = ProviderContainer(overrides: [
      if (channel != null) zeconnectHandoffChannelProvider.overrideWithValue(channel),
      rpcEndpointProvider.overrideWith(_Rpc.new),
      accountProvider.overrideWith(_Accounts.new),
      zeconnectHubProvider.overrideWith((ref) {
        final hub = ZeconnectHub(ref, secrets: secrets = _Secrets(), httpClient: directMailboxClient);
        ref.onDispose(hub.dispose);
        return hub;
      }),
    ]);
    return (c, c.read(zeconnectHubProvider));
  }

  Future<void> show(WidgetTester t, ProviderContainer c) async {
    await t.pumpWidget(UncontrolledProviderScope(
        container: c, child: const MaterialApp(
            localizationsDelegates: appLocalizationsDelegates, home: ZeconnectScreen())));
    for (var i = 0; i < 20; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump();
    }
  }

  testWidgets('a handed-over offer pairs with no tap and shows the app\'s code', (t) async {
    final (c, hub) = await pump(t);
    // The app side's mailbox, over the offer's route (CONNECT §3.1). Made
    // after pump(), which lets it reach the network.
    final route = server!.route;
    final mailbox = Mailbox(route);
    final pairing = ffi.AppPairing.create(
        route, const ffi.AppHello(appName: 'Splitz', maxZat: 1, returnLink: null), DateTime.now().millisecondsSinceEpoch ~/ 1000, 300);
    final offer = pairing.offer().text;
    await t.runAsync(() async {
      final m0 = pairing.msg0();
      await mailbox.put(m0.id, m0.frame);
    });
    c.read(zeconnectHandoffIntakeProvider.notifier).receiveExtra(offer);
    await show(t, c);
    expect(c.read(zeconnectHandoffIntakeProvider), isNull);
    expect(hub.connector!.phase, WalletPhase.handshaking);
    expect(find.text('Connecting to Splitz…'), findsOneWidget);

    // The connector polls on its own timer; fake time drives it, real time
    // lets the mailbox answer.
    Future<void> step() async {
      await t.pump(const Duration(seconds: 2));
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await t.pump();
    }

    String? appCode;
    final id = pairing.offer().msg1Id;
    for (var i = 0; i < 60 && appCode == null; i++) {
      await step();
      final f = await t.runAsync(() => mailbox.get(id));
      if (f == null) continue;
      final paired = pairing.onMsg1(ffi.Fetched(id: id, frame: f),
          DateTime.now().millisecondsSinceEpoch ~/ 1000);
      appCode = paired.confirmationCode;
      await t.runAsync(() => mailbox.put(paired.msg2.id, paired.msg2.frame));
    }
    expect(appCode, isNotNull);
    for (var i = 0; i < 60 && hub.connector!.phase != WalletPhase.confirming; i++) {
      await step();
    }
    await t.pump();
    expect(hub.connector!.phase, WalletPhase.confirming);
    expect((t.widget(find.byKey(const Key('zeconnect_code'))) as Text).data, appCode);
    // A tap meant for Cancel, the button of the screen before, pairs nothing.
    expect(live(t, 'zeconnect_confirm'), isFalse);
    await t.tap(find.byKey(const Key('zeconnect_confirm')), warnIfMissed: false);
    await t.pump();
    expect(hub.connector!.phase, WalletPhase.confirming);
    expect(find.textContaining('whether transactions it names paid this account'), findsOneWidget);

    // A handoff with no valid offer while confirming, then while paired, is
    // dropped: no error over the pairing or the session.
    c.read(zeconnectHandoffIntakeProvider.notifier).receiveExtra('junk');
    await step();
    expect(find.byKey(const Key('zeconnect_error')), findsNothing);
    // A tap whose account cannot be saved pairs nothing, and can be repeated.
    secrets.failsOnce = kZeconnectAccountKey;
    await tapConsent(t, 'zeconnect_confirm');
    await step();
    expect(find.byKey(const Key('zeconnect_error')), findsOneWidget);
    expect(hub.connector!.phase, WalletPhase.confirming);
    // Tapped twice before the confirmation is stored and sent: one pairing,
    // and no error over it.
    await tapConsent(t, 'zeconnect_confirm');
    await t.tap(find.byKey(const Key('zeconnect_confirm')));
    final paired = find.byKey(const Key('zeconnect_paired'));
    for (var i = 0; i < 30 && paired.evaluate().isEmpty; i++) {
      await step();
    }
    expect(hub.accountUuid, 'acct-1');
    expect(find.byKey(const Key('zeconnect_error')), findsNothing);
    expect(find.byKey(const Key('zeconnect_paired')), findsOneWidget);
    c.read(zeconnectHandoffIntakeProvider.notifier).receiveExtra(null);
    await step();
    expect(c.read(zeconnectHandoffIntakeProvider), isNull);
    expect(find.byKey(const Key('zeconnect_error')), findsNothing);
    expect(find.text('No connect code was received.'), findsNothing);
    expect(find.byKey(const Key('zeconnect_paired')), findsOneWidget);
    pairing.close();
    mailbox.close();
    await t.pumpWidget(const SizedBox());
    c.dispose();
    await t.pump(const Duration(seconds: 16)); // an in-flight GET's timeout
  }, skip: zc.isEmpty, timeout: const Timeout(Duration(minutes: 2)));

  testWidgets('a refused handoff shows why and starts nothing', (t) async {
    final (c, hub) = await pump(t);
    c.read(zeconnectHandoffIntakeProvider.notifier).receiveExtra(null);
    await show(t, c);
    expect((t.widget(find.byKey(const Key('zeconnect_error'))) as Text).data,
        'No connect code was received.');
    expect(hub.connector!.phase, WalletPhase.idle);
    expect(find.byKey(const Key('zeconnect_scan')), findsOneWidget);
    await t.pumpWidget(const SizedBox());
    c.dispose();
  }, skip: zc.isEmpty, timeout: const Timeout(Duration(minutes: 2)));
  for (final (label, delivered) in [('an app takes it', true), ('no app takes it', false)]) {
    testWidgets('iOS: once message 1 is stored the app is woken by its return '
        'link as an app link; $label', (t) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final opened = <Uri>[];
      final channel = ZeconnectHandoffChannel(openAppLink: (u) async {
        opened.add(u);
        return delivered;
      });
      final (c, hub) = await pump(t, channel: channel);
      final route = server!.route;
      final mailbox = Mailbox(route);
      const returnLink = 'https://splitz.fyi/zeconnect/return';
      final pairing = ffi.AppPairing.create(
          route,
          const ffi.AppHello(appName: 'Splitz', maxZat: 1, returnLink: returnLink),
          DateTime.now().millisecondsSinceEpoch ~/ 1000,
          300);
      await t.runAsync(() async {
        final m0 = pairing.msg0();
        await mailbox.put(m0.id, m0.frame);
      });
      c.read(zeconnectHandoffIntakeProvider.notifier).receiveExtra(pairing.offer().text);
      await show(t, c);
      for (var i = 0; i < 60 && opened.isEmpty; i++) {
        await t.pump(const Duration(seconds: 2));
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        await t.pump();
      }
      expect(opened, hasLength(1));
      expect(opened.single.toString(), startsWith('$returnLink#'));
      // Message 1 is in the mailbox for the app to read on its turn.
      final m1 = await t.runAsync(() => mailbox.get(pairing.offer().msg1Id));
      expect(m1, isNotNull);
      await t.pump();
      if (delivered) {
        expect(find.byKey(const Key('zeconnect_error')), findsNothing);
        expect(hub.connector!.phase, WalletPhase.handshaking, reason: 'parked for the app\'s turn');
        // The app answers on its turn and wakes the wallet: the approval
        // names the return link's host and counts down (CONNECT §2.2).
        final paired = pairing.onMsg1(ffi.Fetched(id: pairing.offer().msg1Id, frame: m1!),
            DateTime.now().millisecondsSinceEpoch ~/ 1000);
        await t.runAsync(() => mailbox.put(paired.msg2.id, paired.msg2.frame));
        for (var i = 0; i < 60 && hub.connector!.phase != WalletPhase.confirming; i++) {
          await t.runAsync(() => hub.connector!.onForeground());
          await t.pump(const Duration(seconds: 1));
        }
        await t.pump();
        expect(hub.connector!.phase, WalletPhase.confirming);
        expect(find.textContaining('Opened from splitz.fyi. '), findsOneWidget);
        expect(find.textContaining('whether transactions it names paid this account'), findsOneWidget);
        expect(find.textContaining('an app on this phone'), findsNothing);
        String approve() => t
            .widgetList<Text>(find.textContaining('Approve · '))
            .single
            .data!;
        final before = approve();
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 2100)));
        await t.pump(const Duration(seconds: 1));
        expect(approve(), isNot(before), reason: 'the countdown runs');
      } else {
        expect((t.widget(find.byKey(const Key('zeconnect_error'))) as Text).data,
            'Could not reach the app to connect. Try again from the app.');
        expect(hub.connector!.phase, isNot(WalletPhase.handshaking));
      }
      debugDefaultTargetPlatformOverride = null;
      pairing.close();
      mailbox.close();
      await t.pumpWidget(const SizedBox());
      c.dispose();
      await t.pump(const Duration(seconds: 16)); // an in-flight GET's timeout
    }, skip: zc.isEmpty, timeout: const Timeout(Duration(minutes: 2)));
  }
}
