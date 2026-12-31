import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/adapters/local_folder_access.dart';
import 'package:save_sync/adapters/remote_services.dart';
import 'package:save_sync/domain/models/remote.dart';
import 'package:save_sync/domain/operation_log.dart';
import 'package:save_sync/engine/snapshot_details.dart';
import 'package:save_sync/engine/snapshot_listing.dart';
import 'package:save_sync/engine/sync_error.dart';
import 'package:save_sync/platform/remote_opener.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

import '../engine/test_support.dart';
import '../fakes/fake_webdav_server.dart';
import '../fakes/snapshot_trees.dart';
import '../fakes/webdav_harness.dart';

const String _pw = 'pw-SENTINEL-7a1c';

/// Keeps entries exactly as written, so the test sees what the engine logged
/// and not what the redaction filter let through.
class _RawLog implements OperationLog {
  final List<String> lines = <String>[];
  @override
  Future<void> add(
    LogLevel level,
    String operation,
    String message, {
    Map<String, String> fields = const <String, String>{},
  }) async => lines.add('${level.name} $operation $message $fields');

  @override
  Future<List<LogEntry>> read({int? limit}) async => <LogEntry>[];
}

void main() {
  late DavHarness dav;
  late _RawLog log;
  final RelPath game = RelPath(<String>[testGameFolder]);

  setUp(() async {
    dav = await DavHarness.start(password: _pw);
    dav.server.makeDir(<String>['base']);
    log = _RawLog();
  });
  tearDown(() => dav.close());

  WebDavRemote remote({String base = 'base'}) => WebDavRemote(
    id: 'r1',
    name: 'n',
    url: dav.server.url,
    basePath: base,
    username: dav.server.username,
  );

  RemoteOpener opener() => AppRemoteOpener(
    folders: LocalFolderAccess(),
    secrets: dav.secrets,
    log: log,
    clientFactory: FakeWebDavServer.trustingClient,
  );

  SnapshotListing listing() => SnapshotListing(opener: opener(), log: log);

  Future<void> build({String base = 'base'}) async {
    final RemoteHandle h = opener().open(remote(base: base));
    await buildLookAlikeGameFolder(h.storage, game, portableOnly: true);
    h.close();
  }

  String leakText(Iterable<String> extra) {
    final String auth = base64.encode(
      utf8.encode('${dav.server.username}:$_pw'),
    );
    final String all = <String>[...log.lines, ...extra].join('\n');
    expect(all, isNot(contains(_pw)), reason: 'password leaked');
    expect(all, isNot(contains(auth)), reason: 'Authorization value leaked');
    expect(all, isNot(contains('Authorization')));
    expect(all, isNot(contains('Basic ')));
    return all;
  }

  test('the look-alike game folder: results and counts', () async {
    await build();
    final SnapshotListResult r = await listing().list(
      testConfig(remote: remote()),
      'g1',
    );
    final SnapshotsFound f = r as SnapshotsFound;
    expect(f.snapshots, hasLength(rowsOf(NameClass.snapshot).length));
    expect(
      f.partialCount,
      rowsOf(NameClass.partial, portableOnly: true).length,
    );
    expect(
      f.ignoredCount,
      rowsOf(NameClass.ignored, portableOnly: true).length,
    );
  });

  test('details of the look-alike snapshots', () async {
    await build();
    final ListReady last =
        (await listing().watch(testConfig(remote: remote()), 'g1').toList())
                .last
            as ListReady;
    expect(last.detailsComplete, isTrue);
    for (final SnapshotInfo s in last.snapshots) {
      expect(last.details[s.name], const DetailsLoaded(2, 15));
    }
  });

  test('a missing game folder is NoSnapshots(folderMissing)', () async {
    final SnapshotListResult r = await listing().list(
      testConfig(remote: remote()),
      'g1',
    );
    expect((r as NoSnapshots).reason, NoSnapshotsReason.folderMissing);
  });

  test('a missing base path is basePathMissing', () async {
    final SnapshotListResult r = await listing().list(
      testConfig(remote: remote(base: 'no-such-base')),
      'g1',
    );
    expect((r as ListingFailed).error.kind, SyncErrorKind.basePathMissing);
  });

  test('a wrong password is wrongCredentials, with no repeat', () async {
    await dav.secrets.writePassword('r1', 'not-the-password');
    final SnapshotListResult r = await listing().list(
      testConfig(remote: remote()),
      'g1',
    );
    final SyncError e = (r as ListingFailed).error;
    expect(e.kind, SyncErrorKind.wrongCredentials);
    expect(dav.server.requestsOf('PROPFIND'), hasLength(1));
    leakText(<String>[e.message]);
  });

  test('no saved password is passwordUnavailable', () async {
    await dav.secrets.deletePassword('r1');
    final SnapshotListResult r = await listing().list(
      testConfig(remote: remote()),
      'g1',
    );
    expect((r as ListingFailed).error.kind, SyncErrorKind.passwordUnavailable);
    expect(dav.server.requests, isEmpty);
  });

  test('a certificate the system does not trust is trustRequired', () async {
    final DavHarness other = await DavHarness.start(cert: 'self_signed');
    addTearDown(other.close);
    other.server.makeDir(<String>['base']);
    final WebDavRemote r = WebDavRemote(
      id: 'r1',
      name: 'n',
      url: other.server.url,
      basePath: 'base',
      username: other.server.username,
    );
    final SnapshotListing l = SnapshotListing(
      opener: AppRemoteOpener(
        folders: LocalFolderAccess(),
        secrets: other.secrets,
        log: log,
        clientFactory: FakeWebDavServer.trustingClient,
      ),
      log: log,
    );
    final SnapshotListResult res = await l.list(testConfig(remote: r), 'g1');
    final SyncError e = (res as ListingFailed).error;
    expect(e.kind, SyncErrorKind.trustRequired);
    expect(e.trust?.problem, TrustProblem.certificateUntrusted);
    expect(e.trust?.presented, isNotNull);
    expect(e.message, isNot(contains('CN=')));
  });

  test('an http:// remote that is not confirmed is trustRequired', () async {
    final WebDavRemote r = const WebDavRemote(
      id: 'r1',
      name: 'n',
      url: 'http://127.0.0.1:1/dav',
      username: 'u',
    );
    final SnapshotListResult res = await listing().list(
      testConfig(remote: r),
      'g1',
    );
    final SyncError e = (res as ListingFailed).error;
    expect(e.kind, SyncErrorKind.trustRequired);
    expect(e.trust?.problem, TrustProblem.plainHttpNotConfirmed);
  });

  test('a saved address that does not parse is invalidRemote', () async {
    final WebDavRemote r = const WebDavRemote(
      id: 'r1',
      name: 'n',
      url: 'not a url',
      username: 'u',
    );
    final SnapshotListResult res = await listing().list(
      testConfig(remote: r),
      'g1',
    );
    expect((res as ListingFailed).error.kind, SyncErrorKind.invalidRemote);
  });

  test('a listing sends only PROPFIND', () async {
    await build();
    dav.server.requests.clear();
    await listing().watch(testConfig(remote: remote()), 'g1').toList();
    expect(
      dav.server.requests.map((RecordedRequest r) => r.method).toSet(),
      <String>{'PROPFIND'},
    );
  });

  test('no log entry or message holds the password or Authorization', () async {
    await build();
    final List<String> messages = <String>[];
    // Success, a missing game, a wrong password and a missing base path.
    await listing().watch(testConfig(remote: remote()), 'g1').toList();
    await listing().list(testConfig(remote: remote()), 'g1');
    for (final SyncError? e in <SyncError?>[
      await _errorOf(listing(), testConfig(remote: remote(base: 'nope'))),
    ]) {
      if (e != null) messages.add(e.message);
    }
    await dav.secrets.writePassword('r1', 'wrong-$_pw');
    final SnapshotListResult bad = await listing().list(
      testConfig(remote: remote()),
      'g1',
    );
    messages.add((bad as ListingFailed).error.message);
    final String all = leakText(messages);
    expect(all, contains('snapshots.list'));
    expect(all, contains('snapshots.details'));
  });
}

Future<SyncError?> _errorOf(SnapshotListing l, config) async {
  final SnapshotListResult r = await l.list(config, 'g1');
  return r is ListingFailed ? r.error : null;
}
