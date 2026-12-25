// The handoff intake (zeconnect CONNECT §2.1): an offer from a PAIR intent
// extra or from the Vizor zeconnect link is parked; anything else becomes a
// refusal the screen shows, and nothing is parked for pairing.
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zcash_wallet/src/core/navigation/vizor_deep_link.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_handoff.dart';

// The shortest offer text (CONNECT §2: 181 characters, a 127-byte offer).
const offer =
    'zeconnect1:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyAhIiMkJSYnKCkqKywtLi8wMTIzNDU2Nzg5Ojs8PT4_QEFCQ0RFRkdISUpLTE1OT1BRUlNUVVZXWFlaW1xdXl9gYWJjZGVmZ2hpamtsbW5vcHFyc3R1dnd4eXp7fH1-fw';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ProviderContainer c;
  late ZeconnectHandoffIntake intake;
  setUp(() {
    c = ProviderContainer();
    intake = c.read(zeconnectHandoffIntakeProvider.notifier);
  });
  tearDown(() => c.dispose());

  ZeconnectHandoff? state() => c.read(zeconnectHandoffIntakeProvider);

  test('an intent extra holding an offer is parked, and read once', () {
    intake.receiveExtra(offer);
    expect((state()! as ZeconnectHandoffOffer).text, offer);
    expect((intake.take()! as ZeconnectHandoffOffer).text, offer);
    expect(state(), isNull);
    expect(intake.take(), isNull);
  });

  test('a missing, non-text or malformed extra is a refusal, never an offer', () {
    for (final bad in <Object?>[null, 7, '', 'zcash:abc', '$offer\n', 'ZECONNECT1:${offer.substring(11)}']) {
      intake.receiveExtra(bad);
      expect(state(), isA<ZeconnectHandoffRefusal>(), reason: '$bad');
    }
    expect((intake.take()! as ZeconnectHandoffRefusal).reason, isNotEmpty);
  });

  test('the Vizor zeconnect link yields its fragment; any other link is refused', () {
    final prefix = VizorDeepLink.zeconnectLinkPrefix;
    intake.receiveLink('$prefix#$offer');
    expect((intake.take()! as ZeconnectHandoffOffer).text, offer);
    for (final bad in [
      '$prefix#${offer.replaceFirst(':', '%3A')}',
      '$prefix/#$offer',
      '$prefix?a=1#$offer',
      'https://example.com/zeconnect/pair#$offer',
      prefix,
    ]) {
      intake.receiveLink(bad);
      expect(state(), isA<ZeconnectHandoffRefusal>(), reason: bad);
    }
  });

  test('a wake (§2.2), in the extra or on the link, is parked as a wake and never as an offer', () {
    final prefix = VizorDeepLink.zeconnectLinkPrefix;
    intake.receiveExtra('zeconnect1w');
    expect(intake.take(), isA<ZeconnectHandoffWake>());
    intake.receiveLink('$prefix#zeconnect1w');
    expect(intake.take(), isA<ZeconnectHandoffWake>());
    // near misses are refusals, as for any other text that is not an offer
    for (final bad in ['zeconnect1W', 'zeconnect1wx', ' zeconnect1w']) {
      intake.receiveExtra(bad);
      expect(state(), isA<ZeconnectHandoffRefusal>(), reason: bad);
    }
    for (final bad in ['$prefix#zeconnect1wx', '$prefix/#zeconnect1w', 'https://example.com/zeconnect/pair#zeconnect1w']) {
      intake.receiveLink(bad);
      expect(state(), isA<ZeconnectHandoffRefusal>(), reason: bad);
    }
    // an offer after a wake replaces it
    intake.receiveExtra('zeconnect1w');
    intake.receiveExtra(offer);
    expect((intake.take()! as ZeconnectHandoffOffer).text, offer);
  });

  test('a newer handoff replaces an older one', () {
    intake.receiveExtra('bad');
    intake.receiveExtra(offer);
    expect((intake.take()! as ZeconnectHandoffOffer).text, offer);
  });

  test('the screen count says whether a screen reads in place', () {
    expect(intake.screenOpen, isFalse);
    intake.screenOpened();
    expect(intake.screenOpen, isTrue);
    intake.screenClosed();
    intake.screenClosed();
    expect(intake.screenOpen, isFalse);
  });

  group('channel', () {
    const name = kZeconnectHandoffChannelName;
    tearDown(() {
      debugDefaultTargetPlatformOverride = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel(name), null);
    });

    Future<void> deliver(Object? args) => TestDefaultBinaryMessengerBinding
        .instance.defaultBinaryMessenger
        .handlePlatformMessage(
          name,
          const StandardMethodCodec().encodeMethodCall(MethodCall('onPair', args)),
          (_) {},
        );

    test('Android: says ready, then forwards each extra as delivered', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final calls = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel(name), (call) async {
        calls.add(call.method);
        return null;
      });
      final ch = ZeconnectHandoffChannel();
      final got = <({Object? extra, String? from})>[];
      ch.extras.listen(got.add);
      await ch.initialize();
      expect(calls, ['ready']);
      await deliver({'extra': offer});
      await deliver({'extra': null});
      await deliver('not a map');
      await deliver({'extra': offer, 'from': 'org.example.app'});
      await deliver({'extra': offer, 'from': ''});
      await deliver({'extra': offer, 'from': 7});
      await Future<void>.delayed(Duration.zero);
      expect(got.map((e) => e.extra), [offer, null, null, offer, offer, offer]);
      expect(got.map((e) => e.from), [null, null, null, 'org.example.app', null, null]);
      await ch.dispose();
    });

    test('a return link opens only as an app link: https with a fragment, '
        'and a refusal or an error reads as not delivered', () async {
      final opened = <Uri>[];
      var answer = true;
      final ch = ZeconnectHandoffChannel(openAppLink: (u) async {
        opened.add(u);
        return answer;
      });
      const good = 'https://splitz.fyi/zeconnect/return#zeconnect1w';
      expect(await ch.openReturnLink(good), isTrue);
      expect(opened.single.toString(), good);
      for (final bad in [
        'http://splitz.fyi/zeconnect/return#zeconnect1w',
        'https://splitz.fyi/zeconnect/return',
        'https://splitz.fyi/zeconnect/return#',
        'https://user@splitz.fyi/zeconnect/return#zeconnect1w',
        'splitz://zeconnect/return#zeconnect1w',
        'https:///zeconnect/return#zeconnect1w',
        '',
      ]) {
        expect(await ch.openReturnLink(bad), isFalse, reason: bad);
      }
      expect(opened, hasLength(1), reason: 'nothing else reached the launcher');
      answer = false;
      expect(await ch.openReturnLink(good), isFalse, reason: 'no app took it');
      final failing = ZeconnectHandoffChannel(
          openAppLink: (_) async => throw PlatformException(code: 'x'));
      expect(await failing.openReturnLink(good), isFalse);
      await ch.dispose();
      await failing.dispose();
    });

    test('elsewhere the channel is never installed', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final calls = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel(name), (call) async {
        calls.add(call.method);
        return null;
      });
      final ch = ZeconnectHandoffChannel();
      await ch.initialize();
      expect(calls, isEmpty);
      await ch.dispose();
    });
  });
}
