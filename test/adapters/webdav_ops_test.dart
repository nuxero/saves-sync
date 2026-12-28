import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/adapters/webdav_storage.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

import '../fakes/fake_webdav_server.dart';
import '../fakes/webdav_harness.dart';

Matcher failsWith<T extends StorageException>([Pattern? message]) => throwsA(
  isA<T>().having(
    (T e) => e.message,
    'message',
    message == null ? isNotEmpty : contains(message),
  ),
);

class _Row {
  const _Row(this.name, this.method, this.status, this.call, this.expect);
  final String name;
  final String method;
  final int status;
  final Future<Object?> Function(WebDavStorage s) call;
  final Matcher expect;
}

Future<Object?> _drain(Stream<List<int>> s) => s.drain<Object?>();

void main() {
  late DavHarness h;
  late WebDavStorage s;
  setUp(() async {
    h = await DavHarness.start();
    s = h.make(base: 'b');
    await s.createFolder(RelPath(['g']));
    await s.upload(
      RelPath(['g', 'f']),
      Stream<List<int>>.value(<int>[1, 2, 3]),
      length: 3,
    );
    h.server.requests.clear();
  });
  tearDown(() => h.close());

  Future<Object?> list(WebDavStorage s) => s.list(RelPath.root);
  Future<Object?> mkcol(WebDavStorage s) => s.createFolder(RelPath(['n']));
  Future<Object?> put(WebDavStorage s) => s.upload(
    RelPath(['g', 'n']),
    Stream<List<int>>.value(<int>[1]),
    length: 1,
  );
  Future<Object?> move(WebDavStorage s) =>
      s.rename(RelPath(['g']), RelPath(['g2']));
  Future<Object?> del(WebDavStorage s) => s.delete(RelPath(['g']));
  Future<Object?> get(WebDavStorage s) =>
      _drain(s.download(RelPath(['g', 'f'])));

  final Matcher creds = failsWith<StorageAuthFailed>('user name or password');
  final Matcher forbidden = failsWith<StorageAuthFailed>('not allowed');
  final Matcher network = failsWith<StorageNetworkError>('Try again');
  final Matcher noSpace = failsWith<StorageOtherError>('no space left');
  final Matcher notDav = failsWith<StorageOtherError>('WebDAV');

  // One row per line of design 7.1 that a status can reach.
  final List<_Row> rows = <_Row>[
    for (final String m in <String>[
      'PROPFIND',
      'MKCOL',
      'PUT',
      'DELETE',
      'GET',
    ])
      for (final (int, Matcher) x in <(int, Matcher)>[
        (401, creds),
        (403, forbidden),
        (502, network),
        (503, network),
        (504, network),
        (500, network),
        (408, network),
        (425, network),
        (429, network),
        (423, failsWith<StorageOtherError>('locked')),
        // A 400 to PUT and MKCOL is about the name (webdav-compat WC3.11).
        (
          400,
          m == 'PUT' || m == 'MKCOL'
              ? failsWith<StorageOtherError>('does not accept this')
              : failsWith<StorageOtherError>('HTTP 400'),
        ),
        (418, failsWith<StorageOtherError>('HTTP 418')),
        (505, failsWith<StorageOtherError>('HTTP 505')),
        (200, failsWith<StorageOtherError>('does not look like')),
      ])
        if (!(m == 'GET' && x.$1 == 200) &&
            !(m == 'PUT' && x.$1 == 200) &&
            !(m == 'DELETE' && x.$1 == 200))
          _Row('$m ${x.$1}', m, x.$1, switch (m) {
            'PROPFIND' => list,
            'MKCOL' => mkcol,
            'PUT' => put,
            'DELETE' => del,
            _ => get,
          }, x.$2),
    _Row(
      'PROPFIND 404 root',
      'PROPFIND',
      404,
      list,
      failsWith<StorageNotFound>('base path'),
    ),
    _Row('PROPFIND 405', 'PROPFIND', 405, list, notDav),
    _Row('PROPFIND 501', 'PROPFIND', 501, list, notDav),
    _Row('MKCOL 405', 'MKCOL', 405, mkcol, failsWith<StorageAlreadyExists>()),
    _Row('MKCOL 409', 'MKCOL', 409, mkcol, failsWith<StorageNotFound>()),
    _Row('PUT 409', 'PUT', 409, put, failsWith<StorageNotFound>()),
    _Row('PUT 413', 'PUT', 413, put, noSpace),
    _Row('PUT 507', 'PUT', 507, put, noSpace),
    _Row('PUT 405', 'PUT', 405, put, notDav),
    _Row('MOVE 412', 'MOVE', 412, move, failsWith<StorageAlreadyExists>()),
    _Row(
      'MOVE 400',
      'MOVE',
      400,
      move,
      failsWith<StorageOtherError>('does not accept this'),
    ),
    _Row('MOVE 409', 'MOVE', 409, move, failsWith<StorageNotFound>()),
    _Row('MOVE 404', 'MOVE', 404, move, failsWith<StorageNotFound>()),
    _Row('MOVE 403', 'MOVE', 403, move, forbidden),
    _Row('DELETE 404', 'DELETE', 404, del, failsWith<StorageNotFound>()),
    _Row('GET 404', 'GET', 404, get, failsWith<StorageNotFound>()),
    _Row('GET 405', 'GET', 405, get, notDav),
    _Row(
      'MKCOL 301',
      'MKCOL',
      301,
      mkcol,
      failsWith<StorageOtherError>('moved'),
    ),
  ];

  group('status table (design 7.1)', () {
    for (final _Row r in rows) {
      test(r.name, () async {
        // The 404 of a root listing needs a missing base path; others need
        // the resource to exist so that only the forced status can fail.
        if (r.name == 'PROPFIND 404 root') {
          s = h.make(base: 'gone', createBase: false);
        }
        h.server.forceStatus(r.method, r.status);
        await expectLater(r.call(s), r.expect);
      });
    }
  });

  group('createFolder', () {
    test('sends MKCOL with a trailing slash', () async {
      await s.createFolder(RelPath(['g', 'new']));
      expect(h.server.requestsOf('MKCOL').single.path, '/dav/b/g/new/');
    });
  });

  group('rename', () {
    test(
      'a folder: slashes on both ends, Overwrite F, absolute Destination',
      () async {
        await s.rename(RelPath(['g']), RelPath(['g 2']));
        final RecordedRequest m = h.server.requestsOf('MOVE').single;
        expect(m.path, '/dav/b/g/');
        expect(m.headers['overwrite'], 'F');
        expect(
          m.headers['destination'],
          'https://127.0.0.1:${h.server.port}/dav/b/g%202/',
        );
      },
    );

    test('a file: no trailing slashes', () async {
      await s.rename(RelPath(['g', 'f']), RelPath(['g', 'f2']));
      final RecordedRequest m = h.server.requestsOf('MOVE').single;
      expect(m.path, '/dav/b/g/f');
      expect(m.headers['destination'], endsWith('/dav/b/g/f2'));
    });

    test('a missing source sends no MOVE', () async {
      await expectLater(
        s.rename(RelPath(['nope']), RelPath(['x'])),
        failsWith<StorageNotFound>(),
      );
      expect(h.server.requestsOf('MOVE'), isEmpty);
    });

    test('an existing destination is refused and nothing moves', () async {
      await s.createFolder(RelPath(['other']));
      await expectLater(
        s.rename(RelPath(['g']), RelPath(['other'])),
        failsWith<StorageAlreadyExists>(),
      );
      expect(await s.stat(RelPath(['g', 'f'])), isNotNull);
    });
  });

  group('delete', () {
    test('a 207 answer is a failure', () async {
      h.server.forceStatus('DELETE', 207);
      await expectLater(
        del(s),
        failsWith<StorageOtherError>('could not delete'),
      );
    });

    test('409 on a collection is retried once with a trailing slash', () async {
      h.server.forceStatus('DELETE', 409, times: 1);
      await s.delete(RelPath(['g']));
      expect(
        h.server.requestsOf('DELETE').map((r) => r.path).toList(),
        <String>['/dav/b/g', '/dav/b/g/'],
      );
      expect(await s.stat(RelPath(['g'])), isNull);
    });

    test('409 on a file is an error without a retry', () async {
      h.server.forceStatus('DELETE', 409);
      await expectLater(
        s.delete(RelPath(['g', 'f'])),
        failsWith<StorageOtherError>('HTTP 409'),
      );
      expect(h.server.requestsOf('DELETE'), hasLength(1));
    });

    test('200, 202 and 204 are success', () async {
      for (final int code in <int>[200, 202, 204]) {
        h.server.clearFaults();
        h.server.forceStatus('DELETE', code, times: 1);
        await s.delete(RelPath(['g']));
        // The forced answer did not delete anything; the tree is unchanged.
        expect(await s.stat(RelPath(['g'])), isNotNull);
      }
    });
  });

  test('the client never sends COPY, LOCK, PROPPATCH or REPORT', () async {
    await s.rename(RelPath(['g']), RelPath(['h']));
    await s.delete(RelPath(['h']));
    final Set<String> methods = h.server.requests.map((r) => r.method).toSet();
    expect(
      methods.intersection(<String>{'COPY', 'LOCK', 'PROPPATCH', 'REPORT'}),
      isEmpty,
    );
    expect(methods, isNotEmpty);
  });
}
