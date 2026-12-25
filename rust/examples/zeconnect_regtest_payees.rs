//! Prints the default Sapling address of a mnemonic's ZIP 32 account 0
//! (m/32'/1'/0') in regtest and testnet encodings: the payee pair the
//! zeconnect regtest bridge (lib/src/features/zeconnect/zeconnect_regtest.dart)
//! translates between. Regtest and testnet share coin type 1.
//!
//!   cargo run --example zeconnect_regtest_payees -- "<mnemonic>"
use rust_lib_zcash_wallet::wallet::keys;
use sapling_crypto::zip32::ExtendedSpendingKey;
use secrecy::ExposeSecret;
use serde_json::json;
use zcash_address::{ToAddress, ZcashAddress};
use zcash_protocol::consensus::NetworkType;
use zip32::ChildIndex;

fn main() {
    let mnemonic = std::env::args().nth(1).expect("usage: <mnemonic>");
    let seed = keys::mnemonic_to_seed(&mnemonic).expect("mnemonic");
    let master = ExtendedSpendingKey::master(seed.expose_secret());
    let account = ExtendedSpendingKey::from_path(
        &master,
        &[
            ChildIndex::hardened(32),
            ChildIndex::hardened(1),
            ChildIndex::hardened(0),
        ],
    );
    let (_, address) = account.default_address();
    let bytes = address.to_bytes();
    println!(
        "{}",
        json!({
            "regtestSapling": ZcashAddress::from_sapling(NetworkType::Regtest, bytes).to_string(),
            "testSapling": ZcashAddress::from_sapling(NetworkType::Test, bytes).to_string(),
        })
    );
}
