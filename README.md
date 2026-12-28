# zeconnect test wallet (based on Vizor)

An unofficial Android wallet for trying
[zeconnect](https://github.com/zeconnect/zeconnect), the protocol that
connects an app to a Zcash wallet, with test coins.

- It is based on the open-source code of
  [Vizor](https://github.com/chainapsis/vizor-wallet). It is not made or
  endorsed by Vizor or the Keplr team; do not ask them for help with it.
- It runs on Zcash testnet, whose coins are worth nothing. An Android build
  for mainnet is refused.
- Never enter the recovery phrase of a real wallet.

For everyday use, get [Vizor](https://github.com/chainapsis/vizor-wallet)
itself.

## Try it

[Try it on testnet](https://github.com/Splitzapp/splitz/blob/main/docs/TESTNET.md)
has the download and every step, from an empty wallet to a paid bill in Splitz,
an app that connects to it.

## What differs from Vizor

- **Connect an app**: an app such as Splitz pairs with the wallet over
  zeconnect and asks it for payments. The wallet shows each request, and
  nothing is sent until you approve it. The code is in
  `lib/src/features/zeconnect/`, with `ZeconnectPairActivity.kt` and
  `ZeconnectPairHandler.kt` on Android.
- **Sending**: a request can pay several recipients in one transaction, and an
  error after a transaction was stored no longer reads as "not sent".
- **Left out**: testnet voting, and links that belong to the official Vizor.
- **Name, icon and network**: its own name, icon and application id
  (`io.github.zeconnect.testwallet`), so it installs beside Vizor; testnet by
  default.

`git diff 47c382a86` lists every change against the Vizor commit it starts
from.

Only the Android build is prepared. The iOS, macOS, Windows and Linux folders
are Vizor's and still carry its name and settings.

## Build

You need [fvm](https://fvm.app), Rust, the Android SDK, and macOS: the
script that builds zeconnect's native library runs there. Its other
requirements are in the
[zeconnect_wallet README](https://github.com/zeconnect/zeconnect/blob/54fb77041315f233ce8accdcf97b2583fc88e49c/dart/zeconnect_wallet/README.md).

Put zeconnect beside this repository, at the commit `pubspec.yaml` names:

```bash
git clone https://github.com/zeconnect/zeconnect.git ../zeconnect
git -C ../zeconnect checkout 54fb77041315f233ce8accdcf97b2583fc88e49c
```

Build its native library, then the app:

```bash
fvm install
fvm flutter pub get
PROFILE=release ANDROID_ABIS=arm64-v8a tool/zeconnect-native.sh stage
export ZECONNECT_NATIVE_DIR="$(cd ../zeconnect && pwd)/ffi/target/native-release/stage"
fvm flutter build apk --release --target-platform android-arm64 \
  --dart-define=VIZOR_FORM_FACTOR=mobile
```

A release build is signed with your key: set `ANDROID_KEYSTORE_PATH`,
`ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS` and `ANDROID_KEY_PASSWORD`.
The APK is written to `build/app/outputs/flutter-apk/app-release.apk`. It runs
on 64-bit ARM: a phone, or an emulator on a Mac with Apple silicon.

## Tests

```bash
tool/zeconnect-native.sh host
(cd ../zeconnect/mailbox && cargo build --locked --bin zeconnect-mailbox --bin zeconnect-ohttp-relay)
fvm flutter test --dart-define=ZC="$(cd ../zeconnect && pwd)" test/features/zeconnect
cd rust && cargo test
```

## Problems

Open an issue here for this wallet, and in
[zeconnect](https://github.com/zeconnect/zeconnect) for the protocol. For a
vulnerability, see [SECURITY.md](SECURITY.md).

## License

Apache License 2.0, as Vizor. See [LICENSE](LICENSE). The files that differ
from Vizor's were changed for this wallet. Vizor's name and marks belong to
their owners and are used here only to say where the code comes from.
