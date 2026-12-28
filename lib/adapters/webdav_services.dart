/// Builds a [WebDavStorage] from a saved remote (spec `webdav-remote`, WD1.4),
/// with the trust rule the remote holds (spec `webdav-tls`, design 5.1).
library;

import 'dart:io';

import '../domain/models/remote.dart';
import '../domain/operation_log.dart';
import '../domain/rules/webdav_endpoint.dart';
import '../platform/secret_store.dart';
import '../platform/storage_exception.dart';
import 'webdav_http.dart';
import 'webdav_storage.dart';
import 'webdav_trust.dart';

/// Throws [StorageOtherError] when the saved address is not valid, so a
/// broken configuration shows a message and does not crash. An `http://`
/// remote without a confirmation is built, but every call throws
/// [StorageTrustRequired] before it connects (WT2.3).
WebDavStorage createWebDavStorage(
  WebDavRemote remote, {
  required SecretStore secrets,
  OperationLog? log,
  HttpClient Function()? clientFactory,
  DavLimits limits = const DavLimits(),
}) {
  final EndpointResult r = parseWebDavEndpoint(remote.url, remote.basePath);
  if (r is! EndpointValid) {
    throw const StorageOtherError(
      'The server address of this remote is not valid. '
      'Open the remote and check it.',
    );
  }
  return WebDavStorage(
    endpoint: r.endpoint,
    username: remote.username,
    remoteId: remote.id,
    secrets: secrets,
    log: log,
    clientFactory: clientFactory,
    limits: limits,
    trust: DavTrust.forRemote(remote, r.endpoint),
  );
}
