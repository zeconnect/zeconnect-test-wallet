# zeconnect test wallet

An unofficial Vizor wallet for trying
[zeconnect](https://github.com/zeconnect/zeconnect), which lets an app ask your
wallet for a payment. It uses free test coins.

**[Try it on your Android phone](https://github.com/Splitzapp/splitz/blob/main/docs/TESTNET.md)**

Not a [Vizor](https://github.com/chainapsis/vizor-wallet) release. Never enter
the recovery phrase of a real wallet.

## For developers

On a Mac with fvm, Rust and the Android SDK, build with `tool/dev.sh apk` and
test with `tool/dev.sh test`. To see what differs from Vizor:
`git diff 47c382a86 -- lib android rust`.

The Splitz Testnet download opens only the downloaded wallet, not one you build.
To use your own, build
[Splitz for testnet](https://github.com/Splitzapp/splitz/blob/main/docs/APP.md#testnet-build)
too.

## License

[Apache License 2.0](LICENSE), as Vizor. Files that differ from Vizor's were
changed for this wallet.
