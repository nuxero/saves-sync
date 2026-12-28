import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/adapters/webdav_storage.dart';
import 'package:save_sync/data/in_memory_operation_log.dart';
import 'package:save_sync/domain/operation_log.dart';
import 'package:save_sync/platform/remote_storage.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

import '../fakes/awkward_names.dart';
import '../fakes/fake_webdav_server.dart';
import '../fakes/webdav_harness.dart';

const String _head = '<?xml version="1.0"?>';

String _resp(String href, {bool dir = false, int? size}) =>
    '<D:response><D:href>$href</D:href><D:propstat><D:prop>'
    '${dir ? '<D:resourcetype><D:collection/></D:resourcetype>' : '<D:resourcetype/>'}'
    '${size == null ? '' : '<D:getcontentlength>$size</D:getcontentlength>'}'
    '</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>';

String _ms(List<String> responses) =>
    '$_head<D:multistatus xmlns:D="DAV:">${responses.join()}</D:multistatus>';

void main() {
  late DavHarness h;
  setUp(() async => h = await DavHarness.start());
  tearDown(() => h.close());

  Future<void> put(WebDavStorage s, RelPath p, List<int> b) =>
      s.upload(p, Stream<List<int>>.value(b), length: b.length);

  group('Multi-Status styles', () {
    for (final PropfindStyle style in PropfindStyle.values) {
      test('namespace style ${style.name}', () async {
        h.server.style = style;
        final WebDavStorage s = h.make(base: 'b');
        await s.createFolder(RelPath(['d']));
        await put(s, RelPath(['f']), <int>[1, 2, 3]);
        final List<RemoteEntry> l = await s.list(RelPath.root);
        expect(
          {for (final e in l) e.name: (e.type, e.size)},
          {'d': (EntryType.directory, null), 'f': (EntryType.file, 3)},
        );
        expect(l.firstWhere((e) => e.name == 'f').modified, isNotNull);
      });
    }

    test('absolute hrefs, lower-case percent hex, split propstat', () async {
      h.server
        ..absoluteHrefs = true
        ..lowerCasePercent = true
        ..mixedPropstat = true;
      final WebDavStorage s = h.make(base: 'b');
      await s.createFolder(RelPath(['café ☕']));
      await put(s, RelPath(['café ☕', 'x y.sav']), <int>[9, 9]);
      expect((await s.list(RelPath.root)).single.name, 'café ☕');
      final List<RemoteEntry> l = await s.list(RelPath(['café ☕']));
      expect(l.single.name, 'x y.sav');
      expect(l.single.size, 2);
    });

    test('a server that reports no size gives null sizes', () async {
      h.server.reportSize = false;
      final WebDavStorage s = h.make(base: 'b');
      await put(s, RelPath(['f']), <int>[1, 2, 3]);
      expect((await s.list(RelPath.root)).single.size, isNull);
    });

    test('an ISO date and a bad date do not fail the listing', () async {
      final WebDavStorage s = h.make(base: 'b');
      h.server.propfindBody = _ms([
        _resp('/dav/b/', dir: true),
        '<D:response><D:href>/dav/b/f</D:href><D:propstat><D:prop>'
            '<D:resourcetype/><D:getcontentlength>5</D:getcontentlength>'
            '<D:getlastmodified>2025-03-04T05:06:07Z</D:getlastmodified>'
            '</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>',
        '<D:response><D:href>/dav/b/g</D:href><D:propstat><D:prop>'
            '<D:resourcetype/><D:getcontentlength>-4</D:getcontentlength>'
            '<D:getlastmodified>yesterday</D:getlastmodified>'
            '</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>',
      ]);
      final List<RemoteEntry> l = await s.list(RelPath.root);
      final Map<String, RemoteEntry> m = {for (final e in l) e.name: e};
      expect(m['f']!.modified, DateTime.utc(2025, 3, 4, 5, 6, 7));
      expect(m['g']!.modified, isNull);
      expect(m['g']!.size, isNull);
    });
  });

  group('names', () {
    test('awkward names round-trip at every level', () async {
      final WebDavStorage s = h.make(base: 'Base ✓ #1');
      RelPath dir = RelPath.root;
      for (final String n in awkward) {
        dir = dir.child(n);
        await s.createFolder(dir);
        final RelPath f = dir.child('$n.sav');
        await put(s, f, utf8.encode(n));
        expect((await s.stat(f))!.size, utf8.encode(n).length, reason: n);
        final List<RemoteEntry> l = await s.list(dir);
        expect(l.single.name, '$n.sav', reason: n);
        final BytesBuilder b = BytesBuilder();
        await for (final List<int> c in s.download(f)) {
          b.add(c);
        }
        expect(utf8.decode(b.takeBytes()), n);
      }
      // Renaming to and from awkward names keeps both sides right.
      await s.rename(RelPath([awkward.first]), RelPath(['new #name 😀']));
      expect(await s.stat(RelPath([awkward.first])), isNull);
      expect(await s.stat(RelPath(['new #name 😀'])), isNotNull);
    });

    test('the server saw percent-encoded paths, not raw ones', () async {
      final WebDavStorage s = h.make(base: 'my saves');
      await put(s, RelPath(['a b#c?d.sav']), <int>[1]);
      final String path = h.server.requestsOf('PUT').single.path;
      expect(path, '/dav/my%20saves/a%20b%23c%3Fd.sav');
    });
  });

  group('list answers that are not what they should be', () {
    test('a rewritten base path is an error, never an empty list', () async {
      final WebDavStorage s = h.make(base: 'b');
      await put(s, RelPath(['f']), <int>[1]);
      h.server.rewriteBase = '/internal/other';
      await expectLater(
        s.list(RelPath.root),
        throwsA(isA<StorageOtherError>()),
      );
    });

    test(
      'the folder itself missing from the answer is fine when children exist',
      () async {
        final WebDavStorage s = h.make(base: 'b');
        h.server.propfindBody = _ms([_resp('/dav/b/f', size: 3)]);
        expect((await s.list(RelPath.root)).single.name, 'f');
      },
    );

    test('an answer with only the folder is an empty listing', () async {
      final WebDavStorage s = h.make(base: 'b');
      h.server.propfindBody = _ms([_resp('/dav/b/', dir: true)]);
      expect(await s.list(RelPath.root), isEmpty);
    });

    test('hostile and malformed hrefs are skipped and counted', () async {
      final InMemoryOperationLog log = InMemoryOperationLog();
      final WebDavStorage s = h.make(base: 'b', log: log);
      h.server.propfindBody = _ms([
        _resp('/dav/b/', dir: true),
        _resp('/dav/b/ok', size: 1),
        _resp('/dav/b/%2E%2E'),
        _resp('/dav/b/a%2Fb'),
        _resp('/dav/b/nul%00x'),
        _resp('/dav/b/bad%zz'),
        _resp('/dav/b/%FF%FE'),
        _resp('/dav/other/elsewhere'),
        _resp('/dav/b/deep/er'),
        _resp('/dav/b/..'),
      ]);
      final List<RemoteEntry> l = await s.list(RelPath.root);
      expect(l.map((e) => e.name), <String>['ok']);
      final LogEntry e = (await log.read()).firstWhere(
        (x) => x.operation == 'webdav.list_skipped',
      );
      expect(e.fields['count'], '6');
      expect(e.message, isNot(contains('nul')));
    });

    test('listing a file is an error', () async {
      final WebDavStorage s = h.make(base: 'b');
      await put(s, RelPath(['f']), <int>[1]);
      await expectLater(
        s.list(RelPath(['f'])),
        throwsA(isA<StorageOtherError>()),
      );
    });

    test('a 200 answer with a web page is not a WebDAV server', () async {
      final WebDavStorage s = h.make(base: 'b');
      h.server.propfindPlain200 = '<html>Welcome</html>';
      await expectLater(
        s.list(RelPath.root),
        throwsA(
          isA<StorageOtherError>().having(
            (e) => e.message,
            'message',
            contains('WebDAV'),
          ),
        ),
      );
    });

    test('garbage XML is an error with a fixed message', () async {
      final WebDavStorage s = h.make(base: 'b');
      h.server.propfindBody = 'this is not xml <<<';
      await expectLater(
        s.list(RelPath.root),
        throwsA(
          isA<StorageOtherError>().having(
            (e) => e.message,
            'message',
            isNot(contains('xml <<<')),
          ),
        ),
      );
    });

    test('an external entity is never resolved', () async {
      final WebDavStorage s = h.make(base: 'b');
      h.server.propfindBody =
          '$_head<!DOCTYPE x [<!ENTITY xxe SYSTEM "file:///etc/passwd">]>'
          '<D:multistatus xmlns:D="DAV:"><D:response><D:href>&xxe;</D:href>'
          '</D:response></D:multistatus>';
      Object? result;
      try {
        result = await s.list(RelPath.root);
      } on StorageException catch (e) {
        result = e;
      }
      expect(result.toString(), isNot(contains('root:')));
    });

    test('10,000 entries parse in under 2 seconds', () async {
      final WebDavStorage s = h.make(base: 'b');
      for (int i = 0; i < 10000; i++) {
        h.server.putFile(<String>['b', 'file-$i.sav'], const <int>[1]);
      }
      final Stopwatch sw = Stopwatch()..start();
      final List<RemoteEntry> l = await s.list(RelPath.root);
      expect(l, hasLength(10000));
      expect(sw.elapsedMilliseconds, lessThan(2000));
    });

    test('an answer longer than 64 MiB is refused', () async {
      final WebDavStorage s = h.make(base: 'b');
      h.server.propfindBody = _ms(<String>[
        '<!--${'x' * (65 * 1024 * 1024)}-->',
      ]);
      await expectLater(
        s.list(RelPath.root),
        throwsA(isA<StorageOtherError>()),
      );
    });
  });

  group('stat', () {
    test('of the base path itself works', () async {
      final WebDavStorage s = h.make(base: 'b');
      final RemoteEntry e = (await s.stat(RelPath.root))!;
      expect(e.type, EntryType.directory);
      expect(e.name, 'b');
    });

    test('of a missing base path is null, list of it says so', () async {
      final WebDavStorage s = h.make(base: 'nope', createBase: false);
      expect(await s.stat(RelPath.root), isNull);
      await expectLater(
        s.list(RelPath.root),
        throwsA(
          isA<StorageNotFound>().having(
            (e) => e.message,
            'message',
            contains('base path'),
          ),
        ),
      );
    });

    test(
      'a 207 that reports the resource as 404 is null, not a file',
      () async {
        final WebDavStorage s = h.make(base: 'b');
        // The fake answers a plain 404 for a path it does not have, so the
        // path must exist there for the 207 body below to be sent.
        h.server.putFile(['b', 'x'], <int>[1]);
        h.server.propfindBody = _ms([
          '<D:response><D:href>/dav/b/x</D:href>'
              '<D:status>HTTP/1.1 404 Not Found</D:status></D:response>',
        ]);
        // createFolder relies on this null to not take x for a folder.
        expect(await s.stat(RelPath(['x'])), isNull);
      },
    );

    test('a listing skips a child reported as 404 for the whole', () async {
      final WebDavStorage s = h.make(base: 'b');
      h.server.propfindBody = _ms([
        _resp('/dav/b/', dir: true),
        '<D:response><D:href>/dav/b/gone</D:href>'
            '<D:status>HTTP/1.1 404 Not Found</D:status></D:response>',
      ]);
      expect(await s.list(RelPath.root), isEmpty);
    });

    test('a redirect that only adds a slash is followed once', () async {
      final WebDavStorage s = h.make(base: 'b');
      await s.createFolder(RelPath(['g']));
      h.server.requests.clear();
      h.server.redirect(
        'PROPFIND',
        '/dav/b/g',
        'https://127.0.0.1:${h.server.port}/dav/b/g/',
        301,
      );
      final RemoteEntry e = (await s.stat(RelPath(['g'])))!;
      expect(e.type, EntryType.directory);
      final List<String> paths = h.server
          .requestsOf('PROPFIND')
          .map((r) => r.path)
          .toList();
      expect(paths, <String>['/dav/b/g', '/dav/b/g/']);
    });

    test('a relative Location that adds a slash is followed too', () async {
      final WebDavStorage s = h.make(base: 'b');
      await s.createFolder(RelPath(['g']));
      h.server.requests.clear();
      h.server.redirect('PROPFIND', '/dav/b/g', '/dav/b/g/', 308);
      expect((await s.stat(RelPath(['g'])))!.type, EntryType.directory);
    });

    for (final String location in <String>[
      'https://evil.example/dav/b/g/',
      'http://127.0.0.1/dav/b/g/',
      '/dav/other/',
      '/dav/b/g/?x=1',
    ]) {
      test('a redirect to $location is an error, not followed', () async {
        final WebDavStorage s = h.make(base: 'b');
        await s.createFolder(RelPath(['g']));
        h.server.requests.clear();
        h.server.redirect('PROPFIND', '/dav/b/g', location, 302);
        await expectLater(
          s.stat(RelPath(['g'])),
          throwsA(
            isA<StorageOtherError>().having(
              (e) => e.message,
              'message',
              contains('moved'),
            ),
          ),
        );
        expect(h.server.requestsOf('PROPFIND'), hasLength(1));
      });
    }

    test('a slash redirect that repeats is followed only once', () async {
      final WebDavStorage s = h.make(base: 'b');
      await s.createFolder(RelPath(['g']));
      h.server.requests.clear();
      h.server
        ..redirect('PROPFIND', '/dav/b/g', '/dav/b/g/', 301)
        ..redirect('PROPFIND', '/dav/b/g/', '/dav/b/g//', 301);
      await expectLater(
        s.stat(RelPath(['g'])),
        throwsA(isA<StorageOtherError>()),
      );
      expect(h.server.requestsOf('PROPFIND'), hasLength(2));
    });
  });

  test(
    'requests use Depth 1 for list and Depth 0 for stat, never infinity',
    () async {
      final WebDavStorage s = h.make(base: 'b');
      await s.list(RelPath.root);
      await s.stat(RelPath.root);
      final List<String?> depths = h.server
          .requestsOf('PROPFIND')
          .map((r) => r.headers['depth'])
          .toList();
      expect(depths, <String>['1', '0']);
      expect(depths, isNot(contains('infinity')));
    },
  );
}
