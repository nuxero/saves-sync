import 'dart:io';

import 'package:save_sync/adapters/webdav_http.dart';
import 'package:save_sync/adapters/webdav_storage.dart';
import 'package:save_sync/adapters/webdav_trust.dart';
import 'package:save_sync/domain/operation_log.dart';
import 'package:save_sync/domain/rules/webdav_endpoint.dart';

import 'fake_secret_store.dart';
import 'fake_webdav_server.dart';

/// A [WebDavStorage] wired to a [FakeWebDavServer] with the test authority
/// trusted and the right password saved.
class DavHarness {
  DavHarness._(this.server, this.secrets);

  final FakeWebDavServer server;
  final FakeSecretStore secrets;
  int _n = 0;

  static Future<DavHarness> start({
    String prefix = '/dav',
    String cert = 'server',
    String? username,
    String? password,
    bool plainHttp = false,
  }) async {
    final FakeWebDavServer s = await FakeWebDavServer.start(
      prefix: prefix,
      cert: cert,
      plainHttp: plainHttp,
      username: username ?? 'alice',
      password: password ?? 'pässword:1',
    );
    final FakeSecretStore secrets = FakeSecretStore();
    await secrets.writePassword('r1', s.password);
    return DavHarness._(s, secrets);
  }

  /// A storage with its own empty base folder on the server.
  WebDavStorage make({
    String? base,
    String? password,
    OperationLog? log,
    DavLimits limits = const DavLimits(),
    bool createBase = true,
    String? username,
    HttpClient Function()? clientFactory,
    String? url,
    DavTrust? trust,
  }) {
    final String b = base ?? 't-${_n++}';
    if (createBase) server.makeDir(<String>[b]);
    final EndpointResult r = parseWebDavEndpoint(url ?? server.url, b);
    return WebDavStorage(
      endpoint: (r as EndpointValid).endpoint,
      username: username ?? server.username,
      remoteId: 'r1',
      secrets: secrets,
      log: log,
      limits: limits,
      clientFactory: clientFactory ?? FakeWebDavServer.trustingClient,
      trust:
          trust ??
          (server.plainHttp
              ? DavTrust.plainHttp(webDavOrigin(server.url)!)
              : const DavTrust.system()),
    );
  }

  Future<void> close() => server.close();
}
