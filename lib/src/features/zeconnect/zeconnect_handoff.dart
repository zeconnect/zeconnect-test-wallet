/// An app on this phone handing Vizor its zeconnect offer (zeconnect
/// CONNECT §2.1): on Android an explicit `zeconnect.action.PAIR` intent,
/// delivered by MainActivity on [kZeconnectHandoffChannelName]; on iOS and
/// Android the link `https://<deeplink host>/zeconnect/pair#<offer>`,
/// delivered on the incoming-link channel. Both are checked with the kit's
/// rules and parked here until Settings → Connect an app reads them.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:zeconnect_wallet/zeconnect_wallet.dart';

import '../../core/navigation/vizor_deep_link.dart';

const kZeconnectHandoffChannelName = 'com.keplr.vizor/zeconnect_handoff';

/// What arrived: an offer to pair with, or why it was refused.
sealed class ZeconnectHandoff {
  const ZeconnectHandoff();
}

final class ZeconnectHandoffOffer extends ZeconnectHandoff {
  const ZeconnectHandoffOffer(this.text, {this.launchedFrom});
  final String text;

  /// Android: the package that started the PAIR intent, when it shared its
  /// identity (§2.2); Vizor can then return to it. Null otherwise.
  final String? launchedFrom;
}

/// The app's wake (§2.2): it stored message 2, and it is Vizor's turn to
/// read it. Carries nothing; it is never an offer.
final class ZeconnectHandoffWake extends ZeconnectHandoff {
  const ZeconnectHandoffWake();
}

final class ZeconnectHandoffRefusal extends ZeconnectHandoff {
  const ZeconnectHandoffRefusal(this.reason);
  final String reason;
}

/// The one handoff waiting to be read, or null. Memory only: an offer is a
/// one-time pairing secret. A newer handoff replaces an older one; [take]
/// empties it, so each is read once.
class ZeconnectHandoffIntake extends Notifier<ZeconnectHandoff?> {
  @override
  ZeconnectHandoff? build() => null;

  /// The `zeconnect.extra.OFFER` extra of a PAIR intent, null when absent
  /// or not a String, and the package that sent it ([from]), if known.
  void receiveExtra(Object? extra, {String? from}) {
    if (isWakeExtra(extra)) {
      state = const ZeconnectHandoffWake();
      return;
    }
    _receive(() => offerFromIntentExtra(extra), from: from);
  }

  /// A link classified as [VizorDeepLinkRoute.zeconnectPair].
  void receiveLink(String raw) {
    if (isWakeLink(raw, VizorDeepLink.zeconnectLinkPrefix)) {
      state = const ZeconnectHandoffWake();
      return;
    }
    _receive(() => offerFromLink(raw, VizorDeepLink.zeconnectLinkPrefix));
  }

  void _receive(String Function() read, {String? from}) {
    try {
      state = ZeconnectHandoffOffer(read(), launchedFrom: from);
    } on HandoffRefused catch (e) {
      state = ZeconnectHandoffRefusal(e.reason);
    }
  }

  ZeconnectHandoff? take() {
    final h = state;
    state = null;
    return h;
  }

  int _screens = 0;

  /// Whether a Connect-an-app screen is open to read a handoff in place.
  bool get screenOpen => _screens > 0;

  void screenOpened() => _screens++;

  void screenClosed() {
    if (_screens > 0) _screens--;
  }
}

final zeconnectHandoffIntakeProvider =
    NotifierProvider<ZeconnectHandoffIntake, ZeconnectHandoff?>(
      ZeconnectHandoffIntake.new,
    );

/// Receives PAIR intents from MainActivity. Android only installs the
/// channel; elsewhere [initialize] leaves it inert.
class ZeconnectHandoffChannel {
  ZeconnectHandoffChannel({
    MethodChannel? channel,
    Future<bool> Function(Uri link)? openAppLink,
  }) : _channel = channel ?? const MethodChannel(kZeconnectHandoffChannelName),
       _openAppLink = openAppLink ?? _launchAppLinkOnly;

  final MethodChannel _channel;
  final Future<bool> Function(Uri link) _openAppLink;

  /// Opens [link] only in an app that claims it as a Universal Link, never
  /// in a browser (url_launcher's externalNonBrowserApplication is iOS
  /// `universalLinksOnly`).
  static Future<bool> _launchAppLinkOnly(Uri link) =>
      launchUrl(link, mode: LaunchMode.externalNonBrowserApplication);
  final _extras = StreamController<({Object? extra, String? from})>.broadcast();
  bool _initialized = false;

  /// Each PAIR intent's extra, as delivered (null when absent), with the
  /// package that started it when that app shared its identity.
  Stream<({Object? extra, String? from})> get extras => _extras.stream;

  Future<void> initialize() async {
    if (_initialized || kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return;
    }
    _initialized = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method != 'onPair') {
        throw MissingPluginException('Unknown method ${call.method}');
      }
      final args = call.arguments;
      final from = args is Map ? args['from'] : null;
      _extras.add((
        extra: args is Map ? args['extra'] : null,
        from: from is String && from.isNotEmpty ? from : null,
      ));
    });
    try {
      await _channel.invokeMethod<void>('ready');
    } on MissingPluginException {
      // A runner without the channel never delivers a PAIR intent.
    }
  }

  /// Sends [retText] to [package] as `zeconnect.action.RETURN` (§2.2).
  /// True when an activity of that package took it.
  Future<bool> returnTo(String package, String retText) async {
    try {
      return await _channel.invokeMethod<Object?>('returnTo', {
            'package': package,
            'retText': retText,
          }) ==
          'returned';
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// iOS (§2.2): opens [link], the app's return link carrying a wake or a
  /// return text after `#`, only as a Universal Link. True when an app took
  /// it. Anything but an https link with a fragment is not opened, so a
  /// fragment never reaches a browser or a server.
  Future<bool> openReturnLink(String link) async {
    final uri = Uri.tryParse(link);
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.fragment.isEmpty) {
      return false;
    }
    try {
      return await _openAppLink(uri);
    } on PlatformException {
      return false;
    }
  }

  /// [package]'s label on this device, or null.
  Future<String?> appLabel(String package) async {
    try {
      final Object? l = await _channel.invokeMethod<Object?>('appLabel', {'package': package});
      return l is String && l.isNotEmpty ? l : null;
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  Future<void> dispose() async {
    _channel.setMethodCallHandler(null);
    await _extras.close();
  }
}

final zeconnectHandoffChannelProvider = Provider<ZeconnectHandoffChannel>((ref) {
  final c = ZeconnectHandoffChannel();
  ref.onDispose(c.dispose);
  return c;
});
