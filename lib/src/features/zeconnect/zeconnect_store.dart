/// Where zeconnect's secrets live: Vizor's keychain, encrypted under the
/// session password (AppSecureStore).
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:zeconnect_wallet/zeconnect_wallet.dart';

import '../../core/storage/app_secure_store.dart';
import 'zeconnect_logic.dart' show TxQueryBudget;

export 'package:zeconnect_wallet/zeconnect_wallet.dart'
    show RecordStore, SecretStrings;

/// Every key begins `zeconnect_`, which a passcode change re-encrypts
/// (AppSecureStore `_isAppManagedGeneralSecretKey`).
const kZeconnectConnectorKey = 'zeconnect_connector_v1';
const kZeconnectRecordsKey = 'zeconnect_requests_v1';
const kZeconnectAccountKey = 'zeconnect_account_v1';
const kZeconnectTxQueriesKey = 'zeconnect_tx_queries_v1';

/// Vizor's keychain as the package's records and connector read it. A locked
/// session throws rather than reading as empty, so a connector opened while
/// locked is refused and never overwrites a stored session. So does an item
/// that is there and cannot be read: empty, it would say that no pairing is
/// saved, and its records would be deleted.
class AppSecretStrings implements SecretStrings {
  AppSecretStrings([AppSecureStore? store])
    : _store = store ?? AppSecureStore.instance;
  final AppSecureStore _store;

  @override
  Future<String?> read(String key) async {
    final value = await _store.readSecretStringWithOptions(key);
    if (value == null && ((await _store.readString(key)) ?? '').isNotEmpty) {
      throw StateError('$key cannot be read');
    }
    return value;
  }

  @override
  Future<void> write(String key, String value) =>
      _store.writeSecretString(key, value);

  @override
  Future<void> delete(String key) => _store.delete(key);
}

/// The connector's blob, base64 in one keychain item: one item write is the
/// atomic replace the package asks for.
class VizorConnectorStore implements WalletStore {
  VizorConnectorStore(this._s);
  final SecretStrings _s;

  /// Set by [detach]: nothing is stored from then on.
  bool _detached = false;

  /// Deletes the stored connector and stores nothing more: the connector then
  /// lives in memory only. For a wallet about to be erased, which may be
  /// locked, when the keychain takes no write. The stored copy goes first so
  /// that a session which sent frames from memory is never restored to seal
  /// others under the same message keys and mailbox ids.
  Future<void> detach() {
    _detached = true;
    return _s.delete(kZeconnectConnectorKey);
  }

  @override
  Future<Uint8List?> read() async {
    final v = await _s.read(kZeconnectConnectorKey);
    return v == null ? null : base64Decode(v);
  }

  @override
  Future<void> write(Uint8List bytes) async {
    if (_detached) return;
    await _s.write(kZeconnectConnectorKey, base64Encode(bytes));
  }

  @override
  Future<void> delete() async {
    if (_detached) return;
    await _s.delete(kZeconnectConnectorKey);
  }
}

/// The connected app's [TxQueryBudget], saved before an answer leaves, so a
/// restart does not refill it.
class TxQueryStore {
  TxQueryStore(this._s);
  final SecretStrings _s;

  /// Those of [txids] that may be answered at [now] (Unix seconds). Throws
  /// when the keychain cannot be read or written: every id is then unread.
  Future<Set<String>> admit(List<String> txids, int now) async {
    final v = await _s.read(kZeconnectTxQueriesKey);
    final budget = v == null ? TxQueryBudget() : TxQueryBudget.decode(v);
    final ok = budget.admit(txids, now);
    final next = budget.encode();
    if (next != v) await _s.write(kZeconnectTxQueriesKey, next);
    return ok;
  }

  Future<void> clear() => _s.delete(kZeconnectTxQueriesKey);
}
