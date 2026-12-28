import 'dart:io';
import 'dart:math';

import 'package:save_sync/adapters/webdav_http.dart';
import 'package:save_sync/adapters/webdav_storage.dart';
import 'package:save_sync/adapters/webdav_trust.dart';
import 'package:save_sync/domain/rules/webdav_endpoint.dart';
import 'package:save_sync/platform/storage_common.dart';

import 'fake_secret_store.dart';
import 'server_profiles.dart';

/// The real server that `tool/webdav-servers/start.sh` (or a manual run)
/// describes through environment variables (spec `webdav-compat`, design
/// 7.1). Null when `WEBDAV_TEST_URL` is not set.
final class TestServer {
  TestServer._(this.env);

  static TestServer? fromEnvironment() {
    final Map<String, String> env = Platform.environment;
    final String? url = env['WEBDAV_TEST_URL'];
    if (url == null || url.isEmpty) return null;
    return TestServer._(env);
  }

  final Map<String, String> env;

  String get url => env['WEBDAV_TEST_URL']!;
  String get name => env['WEBDAV_TEST_SERVER'] ?? 'unknown';
  String get username => env['WEBDAV_TEST_USER'] ?? 'test';
  String get password => env['WEBDAV_TEST_PASSWORD'] ?? '';
  String? get legacyUrl => env['WEBDAV_TEST_LEGACY_URL'];
  bool get plainHttp => env['WEBDAV_TEST_PLAIN_HTTP'] == '1';
  bool get systemTrust => env['WEBDAV_TEST_SYSTEM_TRUST'] == '1';
  ServerProfile get profile => profileOf(name);

  HttpClient _client() => HttpClient(
    context: SecurityContext(withTrustedRoots: false)
      ..setTrustedCertificates(
        env['WEBDAV_TEST_CA'] ?? 'test/fixtures/webdav/ca.pem',
      ),
  );

  /// A storage on [url] (default: the server URL) with base path [base].
  /// [viaPort] replaces the port, for the cutting proxy.
  Future<WebDavStorage> storage({
    String? base,
    String? url,
    int? viaPort,
    String? password,
    DavLimits limits = const DavLimits(),
  }) async {
    Uri u = Uri.parse(url ?? this.url);
    if (viaPort != null) u = u.replace(port: viaPort);
    final String address = u.toString();
    final FakeSecretStore secrets = FakeSecretStore();
    await secrets.writePassword('r1', password ?? this.password);
    final EndpointValid e = parseWebDavEndpoint(address, base) as EndpointValid;
    return WebDavStorage(
      endpoint: e.endpoint,
      username: username,
      remoteId: 'r1',
      secrets: secrets,
      limits: limits,
      clientFactory: plainHttp || systemTrust ? null : _client,
      trust: plainHttp
          ? DavTrust.plainHttp(webDavOrigin(address)!)
          : const DavTrust.system(),
    );
  }

  /// A fresh, empty base folder `t-<time>-<random>` and its name.
  Future<String> freshFolder([String prefix = 't']) async {
    final String n =
        '$prefix-${DateTime.now().microsecondsSinceEpoch}-'
        '${Random().nextInt(1 << 20)}';
    await (await storage()).createFolder(RelPath([n]));
    return n;
  }

  /// A storage on a fresh, empty base folder.
  Future<WebDavStorage> fresh({DavLimits limits = const DavLimits()}) async =>
      storage(base: await freshFolder(), limits: limits);
}
