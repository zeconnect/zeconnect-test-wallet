#!/usr/bin/env bash
# Builds zeconnect's native library for Vizor from a zeconnect checkout. The
# zeconnect_wallet plugin carries the Dart binding and brings the library
# into the app (its README sections 1 and 3); Vizor links none itself.
#   tool/zeconnect-native.sh host    the host library flutter test loads,
#       $ZECONNECT/ffi/target/debug/libzeconnect_ffi.dylib
#   tool/zeconnect-native.sh stage   the Android jniLibs and the iOS
#       framework, staged in $ZECONNECT/ffi/target/native-release/stage; an
#       app build takes them with
#       ZECONNECT_NATIVE_DIR=$ZECONNECT/ffi/target/native-release/stage
#       (then `cd ios && pod install` again for iOS)
# Without ZECONNECT_NATIVE_DIR the plugin downloads the release library its
# version pins, which a debug build talking to a local http mailbox cannot
# use. ZECONNECT names the zeconnect checkout (default: ../zeconnect, a
# sibling of this repository). stage builds PROFILE=debug (dev-relay) unless
# PROFILE=release.
set -euo pipefail
app="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
zc="${ZECONNECT:-$app/../zeconnect}"
case "${1:-}" in
  host) exec "$zc/ffi/tools/build-native.sh" host ;;
  stage) PROFILE="${PROFILE:-debug}" exec "$zc/ffi/tools/build-native.sh" stage ;;
  *) echo "usage: tool/zeconnect-native.sh host|stage" >&2; exit 2 ;;
esac
