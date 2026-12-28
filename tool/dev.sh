#!/usr/bin/env bash
# Builds or tests the wallet from a fresh clone:
#
#   tool/dev.sh apk     build/app/outputs/flutter-apk/app-release.apk, arm64
#   tool/dev.sh test    the zeconnect tests and the Rust tests
#
# Needs fvm, rustup and the Android SDK with NDK 28.2.13676358. zeconnect is
# fetched into .dart_tool/zeconnect at the commit pubspec.yaml names; ZECONNECT
# names another checkout, which is used as it is.
#
# The APK is signed with the debug key unless ANDROID_KEYSTORE_PATH,
# ANDROID_KEYSTORE_PASSWORD, ANDROID_KEY_ALIAS and ANDROID_KEY_PASSWORD are set.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
case "${1:-}" in apk|test) ;; *) echo "usage: tool/dev.sh apk|test" >&2; exit 2 ;; esac

if [ -z "${ZECONNECT:-}" ]; then
  ZECONNECT="$PWD/.dart_tool/zeconnect"
  ref="$(awk '/zeconnect\/zeconnect\.git/ { getline; print $2 }' pubspec.yaml)"
  [ "${#ref}" -eq 40 ] || { echo "pubspec.yaml names no zeconnect commit" >&2; exit 1; }
  [ -d "$ZECONNECT/.git" ] || git clone -q https://github.com/zeconnect/zeconnect.git "$ZECONNECT"
  git -C "$ZECONNECT" cat-file -e "$ref^{commit}" 2>/dev/null || git -C "$ZECONNECT" fetch -q origin
  git -C "$ZECONNECT" checkout -q --detach "$ref"
fi
ZECONNECT="$(cd "$ZECONNECT" && pwd)"
export ZECONNECT
fvm install
fvm flutter pub get

if [ "$1" = apk ]; then
  # build-native.sh writes into a directory that has a pubspec.yaml. This one is
  # outside android/, or the app would hold the library twice.
  out="$PWD/.dart_tool/zeconnect-native"
  mkdir -p "$out" && touch "$out/pubspec.yaml"
  (cd "$ZECONNECT/ffi" && rustup target add aarch64-linux-android)
  APP_DIR="$out" PROFILE=release ANDROID_ABIS=arm64-v8a "$ZECONNECT/ffi/tools/build-native.sh" android
  ZECONNECT_NATIVE_DIR="$out/android/app/src/main" fvm flutter build apk --release \
    --target-platform android-arm64 --dart-define=VIZOR_FORM_FACTOR=mobile
else
  tool/zeconnect-native.sh host
  (cd "$ZECONNECT/mailbox" && cargo build --locked --bin zeconnect-mailbox --bin zeconnect-ohttp-relay)
  fvm flutter test --dart-define=ZC="$ZECONNECT" test/features/zeconnect
  (cd rust && cargo test)
fi
