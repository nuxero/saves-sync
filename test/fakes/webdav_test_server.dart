import 'dart:io';
import 'dart:math';

import 'package:save_sync/adapters/local_folder_access.dart';
import 'package:save_sync/adapters/remote_services.dart';
import 'package:save_sync/adapters/webdav_http.dart';
import 'package:save_sync/adapters/webdav_storage.dart';
import 'package:save_sync/adapters/webdav_trust.dart';
import 'package:save_sync/domain/models/remote.dart';
import 'package:save_sync/domain/operation_log.dart';
import 'package:save_sync/domain/rules/webdav_endpoint.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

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

  SecurityContext _context() => systemTrust
      ? SecurityContext.defaultContext
      : (SecurityContext(withTrustedRoots: false)..setTrustedCertificates(
          env['WEBDAV_TEST_CA'] ?? 'test/fixtures/webdav/ca.pem',
        ));

  HttpClient _client() => HttpClient(context: _context());

  /// A client whose every connection goes to 127.0.0.1:[proxyPort] (the
  /// cutting proxy), while TLS checks the certificate against the real host
  /// and `Host` stays the real one. The URL does not change, so this works
  /// for a server that is not on loopback too.
  HttpClient _routedClient(int proxyPort) {
    final HttpClient c = HttpClient();
    c.connectionFactory =
        (Uri uri, String? proxyHost, int? proxyPortArg) async {
          final Future<Socket> socket =
              Socket.connect(InternetAddress.loopbackIPv4, proxyPort).then((
                Socket raw,
              ) async {
                if (uri.scheme != 'https') return raw;
                return SecureSocket.secure(
                  raw,
                  host: uri.host,
                  context: _context(),
                );
              });
          return ConnectionTask.fromSocket(socket, () {});
        };
    return c;
  }

  final List<String> _made = <String>[];

  /// The client factory the tests pass to `AppRemoteOpener`: trusts the test
  /// CA, or null for plain `http://` and for a server the system trusts.
  HttpClient Function()? get clientFactory =>
      plainHttp || systemTrust ? null : _client;

  /// A saved remote on this server with base path [base]. An `http://`
  /// server is confirmed for its origin, as the user would have done.
  WebDavRemote remote({String? base, String? url}) {
    final String address = url ?? this.url;
    return WebDavRemote(
      id: 'r1',
      name: 'test server',
      url: address,
      basePath: base,
      username: username,
      plainHttpConfirmedFor: plainHttp ? webDavOrigin(address) : null,
    );
  }

  /// An opener like the app's, with the password of this server saved (or
  /// [password] instead).
  Future<AppRemoteOpener> opener({
    required OperationLog log,
    String? password,
  }) async {
    final FakeSecretStore secrets = FakeSecretStore();
    await secrets.writePassword('r1', password ?? this.password);
    return AppRemoteOpener(
      folders: LocalFolderAccess(),
      secrets: secrets,
      log: log,
      clientFactory: clientFactory,
    );
  }

  /// A storage on [url] (default: the server URL) with base path [base].
  /// [viaProxy] sends every connection through the cutting proxy on that
  /// local port.
  Future<WebDavStorage> storage({
    String? base,
    String? url,
    int? viaProxy,
    String? password,
    DavLimits limits = const DavLimits(),
  }) async {
    final String address = url ?? this.url;
    final FakeSecretStore secrets = FakeSecretStore();
    await secrets.writePassword('r1', password ?? this.password);
    final EndpointValid e = parseWebDavEndpoint(address, base) as EndpointValid;
    return WebDavStorage(
      endpoint: e.endpoint,
      username: username,
      remoteId: 'r1',
      secrets: secrets,
      limits: limits,
      clientFactory: viaProxy != null
          ? () => _routedClient(viaProxy)
          : (plainHttp || systemTrust ? null : _client),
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
    _made.add(n);
    return n;
  }

  /// Tries to delete every folder that [freshFolder] made, and returns the
  /// ones it could not delete, which it also prints for manual cleanup. It
  /// does not throw: the server may be the reason a test failed.
  Future<List<String>> cleanUp() async {
    final List<String> left = <String>[];
    WebDavStorage? s;
    try {
      s = await storage();
      for (final String n in _made) {
        try {
          await s.delete(RelPath([n]));
        } on StorageNotFound {
          // Already gone.
        } catch (e) {
          left.add('$n (${e.runtimeType})');
        }
      }
    } catch (e) {
      left.addAll(_made.map((String n) => '$n (${e.runtimeType})'));
    } finally {
      s?.close();
    }
    _made.clear();
    if (left.isNotEmpty) {
      // ignore: avoid_print
      print('$name: left on the server, delete by hand: ${left.join(', ')}');
    }
    return left;
  }

  /// A storage on a fresh, empty base folder.
  Future<WebDavStorage> fresh({DavLimits limits = const DavLimits()}) async =>
      storage(base: await freshFolder(), limits: limits);
}
