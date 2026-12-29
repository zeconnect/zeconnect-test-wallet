//! Requests of a connected app: what the transaction built for one carries,
//! and what the wallet's own scanned state later says of it.
use super::*;
use crate::wallet::sync::{latest_send_expiry, propose_send_multi, transactions_paying};

/// Pays `uri` as Vizor pays an app's request and returns the transaction.
fn pay_uri(
    wallet: &Wallet,
    account: &fixture::Account,
    chain: &Chain,
    uri: &str,
) -> zcash_primitives::transaction::Transaction {
    let proposal = propose_send_multi(&wallet.path, NETWORK, &account.uuid, "app", uri).unwrap();
    execute(wallet, account, proposal.proposal_id, "app", chain.tip());
    wallet.last_built().0
}

fn unified(account: &fixture::Account, index: u32) -> String {
    unified_with(account, index, None)
}

fn with_transparent(account: &fixture::Account, index: u32) -> String {
    let receiver = transparent::address::TransparentAddress::PublicKeyHash([7; 20]);
    unified_with(account, index, Some(receiver))
}

fn unified_with(
    account: &fixture::Account,
    index: u32,
    other: Option<transparent::address::TransparentAddress>,
) -> String {
    let receiver = account
        .parent()
        .address_at(index, orchard::keys::Scope::External);
    zcash_keys::address::Address::from(
        zcash_keys::address::UnifiedAddress::from_receivers(
            Some(receiver),
            None,
            other,
            None,
            None,
        )
        .unwrap(),
    )
    .encode(&NETWORK)
}

/// The amount and memo of each output of `tx` that `payee` decrypts.
fn received(
    payee: &Wallet,
    height: u32,
    tx: &zcash_primitives::transaction::Transaction,
) -> Vec<(u64, MemoBytes)> {
    let ufvks = payee.db().get_unified_full_viewing_keys().unwrap();
    let mut out: Vec<_> =
        zcash_client_backend::decrypt_transaction(&NETWORK, Some(height.into()), None, tx, &ufvks)
            .ironwood_outputs()
            .iter()
            .map(|o| (o.note().0.value().inner(), o.memo().clone()))
            .collect();
    out.sort_by_key(|(value, _)| *value);
    out
}

/// A funded wallet, its account, and another wallet to be paid.
fn payer_and_payee() -> (Chain, Wallet, fixture::Account, Wallet) {
    let mut chain = Chain::new();
    let mut wallet = Wallet::new(4, activation());
    let account = wallet.account().clone();
    for _ in 0..4 {
        chain.pay(&account.parent(), 21_000_000, false);
    }
    chain.mine(12);
    wallet.scan(&chain);
    (chain, wallet, account, Wallet::new(5, activation()))
}

/// The request of `test/features/zeconnect/zeconnect_memo_test.dart`, as the
/// connector hands it to Vizor there: 0.001 ZEC with a memo, and 0.002
/// without one.
const APP_URI: &str = include_str!("app_request_uri.txt");
const APP_MEMO: &str = "Dinner, row 1\nrow 2 \u{e9} \u{1f35c}";

#[test]
fn the_memo_of_an_apps_request_is_the_memo_its_payee_reads() {
    isolated!(the_memo_of_an_apps_request_is_the_memo_its_payee_reads);
    let (chain, wallet, account, payee) = payer_and_payee();
    let uri = APP_URI.trim();
    let to = unified(payee.account(), 0);
    assert!(
        uri.contains(&to),
        "the request pays another wallet than {to}"
    );
    let shown = crate::wallet::sync::payment_uri_outputs(uri).unwrap();
    assert_eq!(shown[0].memo.as_deref(), Some(APP_MEMO));
    let tx = pay_uri(&wallet, &account, &chain, uri);
    let got = received(&payee, chain.tip() + 1, &tx);
    assert_eq!(got.len(), 2);
    assert_eq!((got[0].0, got[1].0), (100_000, 200_000));
    let mut memo = [0u8; 512];
    memo[..APP_MEMO.len()].copy_from_slice(APP_MEMO.as_bytes());
    assert_eq!(got[0].1.as_array(), &memo);
    assert_eq!(got[1].1, MemoBytes::empty());
}

/// Nothing built for a proposal, however late, outlives the bound read when
/// it was made; a transaction built at once is within it too.
#[test]
fn no_send_expires_above_the_latest_expiry() {
    isolated!(no_send_expires_above_the_latest_expiry);
    let (chain, wallet, account, payee) = payer_and_payee();
    let bound = latest_send_expiry(&wallet.path, NETWORK).unwrap();
    let uri = format!("zcash:{}?amount=0.001", unified(payee.account(), 0));
    let tx = pay_uri(&wallet, &account, &chain, &uri);
    let expiry = u32::from(tx.expiry_height());
    assert!(expiry > chain.tip() && expiry <= bound, "{expiry} {bound}");

    let proposal = propose_send_multi(&wallet.path, NETWORK, &account.uuid, "late", &uri).unwrap();
    // The last live tip at which the proposal is still built: the next one
    // is at its own expiry.
    let delta = expiry - chain.tip() - 1;
    let last_tip = chain.tip() + delta - 1;
    execute(&wallet, &account, proposal.proposal_id, "late", last_tip);
    let late = u32::from(wallet.last_built().0.expiry_height());
    assert_eq!(late, last_tip + 1 + delta);
    assert!(late > expiry && late <= bound, "{late} {bound}");
}

#[test]
fn a_wallet_that_knows_no_height_has_no_latest_expiry() {
    isolated!(a_wallet_that_knows_no_height_has_no_latest_expiry);
    let wallet = Wallet::new(4, activation());
    assert!(latest_send_expiry(&wallet.path, NETWORK).is_ok());
    let conn = rusqlite::Connection::open(&wallet.path).unwrap();
    conn.execute_batch("DELETE FROM scan_queue; DELETE FROM blocks;")
        .unwrap();
    drop(conn);
    assert!(latest_send_expiry(&wallet.path, NETWORK).is_err());
}

#[test]
fn a_mined_payment_is_found_by_every_output_it_pays() {
    isolated!(a_mined_payment_is_found_by_every_output_it_pays);
    let (mut chain, mut wallet, account, payee) = payer_and_payee();
    let (a, b) = (unified(payee.account(), 0), unified(payee.account(), 1));
    let before = chain.tip();
    let uri = format!(
        "zcash:?address={a}&amount=0.001&address.1={a}&amount.1=0.001&address.2={b}&amount.2=0.003"
    );
    let tx = pay_uri(&wallet, &account, &chain, &uri);
    let find = |wallet: &Wallet, above: u32, outputs: &[(&str, u64)]| {
        let outputs: Vec<_> = outputs.iter().map(|(a, z)| (a.to_string(), *z)).collect();
        transactions_paying(&wallet.path, NETWORK, &account.uuid, above, &outputs)
    };
    let all = [(&*a, 100_000), (&*b, 300_000), (&*a, 100_000)];
    assert_eq!(find(&wallet, before, &all), Ok(vec![]), "not mined yet");

    let height = chain.mine_tx(&tx);
    chain.mine(2);
    wallet.scan(&chain);
    let found = vec![(hex::encode(tx.txid().as_ref()), height)];
    assert_eq!(find(&wallet, before, &all), Ok(found.clone()));
    assert_eq!(find(&wallet, height - 1, &all), Ok(found.clone()));
    assert_eq!(find(&wallet, before, &[(&b, 300_000)]), Ok(found.clone()));
    // The same payee under an address with a second receiver, as one of the
    // two is what a send recovered from the chain is stored under.
    let wider = with_transparent(payee.account(), 1);
    assert_ne!(wider, b);
    assert_eq!(find(&wallet, before, &[(&wider, 300_000)]), Ok(found));

    // Another amount, another payee, one output asked for thrice, and a
    // transaction mined no later than the height given.
    assert_eq!(find(&wallet, before, &[(&b, 300_001)]), Ok(vec![]));
    let c = unified(payee.account(), 2);
    assert_eq!(find(&wallet, before, &[(&c, 300_000)]), Ok(vec![]));
    assert_eq!(find(&wallet, before, &[(&*a, 100_000); 3]), Ok(vec![]));
    assert_eq!(find(&wallet, height, &all), Ok(vec![]));
    assert!(find(&wallet, before, &[]).is_err());
    assert!(find(&wallet, before, &[("nowhere", 1)]).is_err());
    let other = transactions_paying(
        &payee.path,
        NETWORK,
        &payee.account().uuid,
        before,
        &[(a.clone(), 100_000)],
    );
    assert_eq!(other, Ok(vec![]), "a payment received is not one made");
    let absent = transactions_paying(
        &wallet.path,
        NETWORK,
        &payee.account().uuid,
        before,
        &[(a.clone(), 100_000)],
    );
    assert!(absent.is_err(), "an account of another wallet: {absent:?}");
}

#[test]
fn a_swap_deposit_is_found_by_its_transparent_address() {
    isolated!(a_swap_deposit_is_found_by_its_transparent_address);
    let (mut chain, mut wallet, account, _) = payer_and_payee();
    let before = chain.tip();
    let deposit = zcash_keys::address::Address::Transparent(
        transparent::address::TransparentAddress::PublicKeyHash([23; 20]),
    )
    .encode(&NETWORK);
    let flow = "deposit";
    let proposal = crate::wallet::sync::propose_send(
        &wallet.path,
        NETWORK,
        &account.uuid,
        flow,
        &deposit,
        1_000_000,
        None,
    )
    .unwrap();
    execute(&wallet, &account, proposal.proposal_id, flow, chain.tip());
    let tx = wallet.last_built().0;
    let height = chain.mine_tx(&tx);
    wallet.scan(&chain);
    assert_eq!(
        transactions_paying(
            &wallet.path,
            NETWORK,
            &account.uuid,
            before,
            &[(deposit, 1_000_000)]
        ),
        Ok(vec![(hex::encode(tx.txid().as_ref()), height)])
    );
}

/// CONNECT §6.2 rules 1 and 9: one transaction with one output for each
/// payee, shielded, P2PKH and P2SH.
#[test]
fn a_request_pays_shielded_and_transparent_payees_together() {
    isolated!(a_request_pays_shielded_and_transparent_payees_together);
    use transparent::address::TransparentAddress::{PublicKeyHash, ScriptHash};
    let (mut chain, mut wallet, account, payee) = payer_and_payee();
    let before = chain.tip();
    let to = unified(payee.account(), 0);
    let (key, script) = (PublicKeyHash([23; 20]), ScriptHash([24; 20]));
    let [t_key, t_script] =
        [key, script].map(|a| zcash_keys::address::Address::Transparent(a).encode(&NETWORK));
    let uri = format!(
        "zcash:?address={to}&amount=0.001&address.1={t_key}&amount.1=0.002&address.2={t_script}&amount.2=0.003"
    );
    let tx = pay_uri(&wallet, &account, &chain, &uri);
    let mut public: Vec<_> = tx
        .transparent_bundle()
        .unwrap()
        .vout
        .iter()
        .map(|o| (o.value().into_u64(), o.recipient_address()))
        .collect();
    public.sort_by_key(|(value, _)| *value);
    assert_eq!(public, [(200_000, Some(key)), (300_000, Some(script))]);
    assert!(tx.transparent_bundle().unwrap().vin.is_empty());
    let height = chain.mine_tx(&tx);
    assert_eq!(received(&payee, height, &tx).len(), 1);
    wallet.scan(&chain);
    let outputs = [(to, 100_000), (t_key, 200_000), (t_script, 300_000)];
    let find = |outputs: &[(String, u64)]| {
        transactions_paying(&wallet.path, NETWORK, &account.uuid, before, outputs)
    };
    assert_eq!(find(&outputs), Ok(vec![(hex::encode(tx.txid().as_ref()), height)]));
    let [_, (t_key, _), (t_script, _)] = outputs;
    assert_eq!(find(&[(t_key, 300_000), (t_script, 200_000)]), Ok(vec![]));
}

/// The same seed in a wallet that did not make the payment: it sees a spend
/// and not whom it paid, so it answers neither way.
#[test]
fn a_sent_transaction_with_unknown_outputs_is_no_empty_answer() {
    isolated!(a_sent_transaction_with_unknown_outputs_is_no_empty_answer);
    let (mut chain, wallet, account, payee) = payer_and_payee();
    let before = chain.tip();
    let to = unified(payee.account(), 0);
    let tx = pay_uri(
        &wallet,
        &account,
        &chain,
        &format!("zcash:{to}?amount=0.001"),
    );
    let height = chain.mine_tx(&tx);
    let mut other = Wallet::new(4, activation());
    let uuid = other.account().uuid.clone();
    other.scan(&chain);
    let ask = |above, to: &str| {
        transactions_paying(&other.path, NETWORK, &uuid, above, &[(to.into(), 100_000)])
    };
    assert!(ask(before, &to).is_err());
    assert_eq!(ask(height, &to), Ok(vec![]), "nothing sent above it");
}
