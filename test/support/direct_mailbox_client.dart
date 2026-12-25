import 'package:zcash_wallet/src/core/network/network_http_client.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_http.dart';

/// zeconnect's mailbox client with Tor off, without the Rust bridge that
/// reads the wallet's Tor setting: a host test over a local mailbox.
ZeconnectNetworkClient directMailboxClient() => ZeconnectNetworkClient(
  NetworkHttpClient(torDesired: () => false, torBootstrapping: () => false),
);
