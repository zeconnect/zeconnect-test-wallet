/// Loading the zeconnect native library, and the switch that turns the
/// feature on.
library;

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:zeconnect_wallet/zeconnect_wallet.dart';

/// The "Connect an app" entry, on unless built with
/// `--dart-define=VIZOR_ZECONNECT=false`.
const kZeconnectEnabled = bool.fromEnvironment(
  'VIZOR_ZECONNECT',
  defaultValue: true,
);

bool _loaded = false;

/// Whether the library was opened. False when the feature is off, on a
/// platform with no linked library, or when opening it failed.
bool get zeconnectAvailable => _loaded;

/// Opens libzeconnect_ffi once. On iOS and Android the zeconnect_wallet
/// plugin brings it into the app (tool/zeconnect-native.sh stage builds it
/// from source); any other platform needs
/// `--dart-define=ZECONNECT_LIBRARY=<path>` and is otherwise unavailable.
void loadZeconnectOnce({void Function(String)? log}) {
  if (_loaded || !kZeconnectEnabled) return;
  const hostPath = String.fromEnvironment('ZECONNECT_LIBRARY');
  if (!Platform.isIOS && !Platform.isAndroid && hostPath.isEmpty) {
    log?.call('zeconnect: no native library for this platform'); // l10n-ignore: log text
    return;
  }
  try {
    loadZeconnectLibrary();
    _loaded = true;
  } on Object catch (e) {
    log?.call('zeconnect: native library not loaded: $e'); // l10n-ignore: log text
  }
}

@visibleForTesting
void markZeconnectLoadedForTest() => _loaded = true;
