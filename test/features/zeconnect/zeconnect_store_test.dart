import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zcash_wallet/src/core/storage/app_secure_store.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_logic.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_store.dart';
import 'package:zcash_wallet/src/rust/frb_generated.dart';

void main() {
  setUpAll(() => RustLib.initMock(api: _RustSecretApiFake()));
  tearDownAll(RustLib.dispose);

  const p0 = 'Firstpass1!';
  const p1 = 'Secondpass1!';

  late AppSecureStore secure;
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    secure = AppSecureStore.testing(storage: const FlutterSecureStorage());
    await secure.configurePassword(p0);
    await secure.writeAccountMnemonic('acct', 'abandon abandon abandon');
  });

  test('the connector blob and the records survive a passcode change', () async {
    final s = AppSecretStrings(secure);
    final blob = VizorConnectorStore(s);
    await blob.write(Uint8List.fromList([1, 2, 3]));
    final id = Uint8List(16)..[3] = 4;
    await RecordStore(s, kZeconnectRecordsKey).put(id, const RequestRecord(RecordState.declined));
    await s.write(kZeconnectAccountKey, 'acct');

    expect(await secure.changePassword(currentPassword: p0, newPassword: p1), isTrue);
    secure.clearSessionPassword();
    expect(await secure.verifyPassword(p1), isTrue);

    expect(await blob.read(), [1, 2, 3]);
    expect((await RecordStore(s, kZeconnectRecordsKey).load())[id]!.state, RecordState.declined);
    expect(await s.read(kZeconnectAccountKey), 'acct');
  });

  test('the ids asked about outlive a restart, and disconnecting forgets them', () async {
    final s = AppSecretStrings(secure);
    final ids = [for (var i = 0; i < kTxIdsPerDay; i++) 'id$i'];
    expect((await TxQueryStore(s).admit(ids, 1000)).length, kTxIdsPerDay);
    expect(await TxQueryStore(s).admit(['new', 'id3'], 2000), {'id3'});
    await TxQueryStore(s).clear();
    expect(await TxQueryStore(s).admit(['new'], 2000), {'new'});
  });

  test('ids that cannot be counted are not answered', () async {
    final s = AppSecretStrings(secure);
    await TxQueryStore(s).admit(['a'], 1000);
    secure.clearSessionPassword();
    await expectLater(TxQueryStore(s).admit(['a'], 1000), throwsStateError);
  });

  test('a locked session refuses to read rather than reading empty', () async {
    final s = AppSecretStrings(secure);
    await VizorConnectorStore(s).write(Uint8List.fromList([9]));
    secure.clearSessionPassword();
    await expectLater(VizorConnectorStore(s).read(), throwsStateError);
  });

  test('an item that is there and cannot be read throws; one that is not there is empty', () async {
    final s = AppSecretStrings(secure);
    expect(await s.read(kZeconnectConnectorKey), isNull);
    await secure.writePlain(kZeconnectConnectorKey, 'not a sealed item');
    await expectLater(VizorConnectorStore(s).read(), throwsStateError);
    await s.write(kZeconnectConnectorKey, 'eA==');
    expect(await VizorConnectorStore(s).read(), [0x78]);
  });
}

/// The wallet's Rust secret API, as `test/core/storage/app_secure_store_test.dart`
/// fakes it.
class _RustSecretApiFake implements RustLibApi {
  @override
  Future<Uint8List> crateApiSecretDecryptSecretPayload({
    required String payloadJson,
    required String password,
    required String saltBase64,
  }) async {
    final payload = jsonDecode(payloadJson) as Map<String, dynamic>;
    final cipherText = payload['c'] as String;
    final mac = payload['m'] as String;
    if (mac != _fakeMac(password, saltBase64, cipherText)) {
      throw StateError('Failed to decrypt secure-storage payload');
    }
    return Uint8List.fromList(base64Decode(cipherText));
  }

  @override
  Future<String> crateApiSecretDeriveSecretPasswordVerifier({
    required String password,
    required String saltBase64,
  }) async {
    return base64Encode(utf8.encode('$saltBase64:$password'));
  }

  @override
  Future<String> crateApiSecretEncryptSecretPayload({
    required List<int> plainBytes,
    required String password,
    required String saltBase64,
  }) async {
    final cipherText = base64Encode(plainBytes);
    return jsonEncode({
      'v': 1,
      'n': base64Encode(utf8.encode('test-nonce')),
      'c': cipherText,
      'm': _fakeMac(password, saltBase64, cipherText),
    });
  }

  String _fakeMac(String password, String saltBase64, String cipherText) {
    return base64Encode(utf8.encode('$password:$saltBase64:$cipherText'));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
