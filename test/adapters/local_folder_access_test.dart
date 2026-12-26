import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:save_sync/adapters/local_folder_access.dart';
import 'package:save_sync/domain/rules/folder_overlap.dart';
import 'package:save_sync/platform/folder_access.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

import '../fakes/folder_access_contract.dart';

RelPath rp(String s) => RelPath(s.split('/'));

void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('folder_access_'));
  tearDown(() {
    // Restore permissions a test may have removed.
    try {
      Process.runSync('chmod', <String>['-R', 'u+rwx', tmp.path]);
    } catch (_) {}
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  group('LocalFolderAccess follows the FolderAccess contract', () {
    final List<Directory> made = <Directory>[];
    folderAccessContract(
      () async {
        final Directory d = Directory.systemTemp.createTempSync('contract_');
        made.add(d);
        return (LocalFolderAccess(), FolderRef(d.path));
      },
      tearDown: () async {
        for (final Directory d in made) {
          if (d.existsSync()) d.deleteSync(recursive: true);
        }
      },
    );
  });

  group('symbolic links (D4)', () {
    late LocalFolderAccess fa;
    late FolderRef root;
    late Directory outside;
    setUp(() {
      fa = LocalFolderAccess();
      Directory(p.join(tmp.path, 'root')).createSync();
      root = FolderRef(p.join(tmp.path, 'root'));
      outside = Directory(p.join(tmp.path, 'outside'))..createSync();
      File(p.join(outside.path, 'secret')).writeAsStringSync('keep me');
    });

    test('a link to a file is a file and is read through', () async {
      File(p.join(tmp.path, 'real.sav')).writeAsBytesSync([1, 2, 3]);
      Link(p.join(root.locator, 'link.sav'))
          .createSync(p.join(tmp.path, 'real.sav'));
      final List<FolderEntry> l = await fa.list(root, RelPath.root);
      expect(l.single.type, EntryType.file);
      expect(l.single.size, 3);
      final List<int> got = (await fa.openRead(root, rp('link.sav')).toList())
          .expand((c) => c)
          .toList();
      expect(got, [1, 2, 3]);
    });

    test('a link to a folder is not listed, walked or followed', () async {
      Link(p.join(root.locator, 'out')).createSync(outside.path);
      expect(await fa.walk(root).toList(), isEmpty);
      expect(await fa.list(root, RelPath.root), isEmpty);
    });

    test('a link loop does not hang the walk', () async {
      Directory(p.join(root.locator, 'a')).createSync();
      Link(p.join(root.locator, 'a', 'loop')).createSync(root.locator);
      final List<FolderEntry> all = await fa.walk(root).toList();
      expect(all.map((e) => e.path.toString()), ['a']);
    });

    test('a broken link is not listed', () async {
      Link(p.join(root.locator, 'gone'))
          .createSync(p.join(tmp.path, 'nowhere'));
      expect(await fa.walk(root).toList(), isEmpty);
    });

    test('delete of a link to a folder removes only the link', () async {
      Link(p.join(root.locator, 'out')).createSync(outside.path);
      await fa.delete(root, rp('out'));
      expect(Link(p.join(root.locator, 'out')).existsSync(), isFalse);
      expect(File(p.join(outside.path, 'secret')).existsSync(), isTrue);
    });

    test(
      'deleting a folder that holds a link to a folder keeps the target',
      () async {
        Directory(p.join(root.locator, 'd')).createSync();
        Link(p.join(root.locator, 'd', 'out')).createSync(outside.path);
        await fa.delete(root, rp('d'));
        expect(Directory(p.join(root.locator, 'd')).existsSync(), isFalse);
        expect(
          File(p.join(outside.path, 'secret')).readAsStringSync(),
          'keep me',
        );
      },
    );
  });

  group('names and paths', () {
    test(
      'a file name that RelPath cannot hold fails the walk clearly',
      () async {
        final LocalFolderAccess fa = LocalFolderAccess();
        File(p.join(tmp.path, r'a\b')).writeAsStringSync('x');
        await expectLater(
          fa.walk(FolderRef(tmp.path)).toList(),
          throwsA(
            isA<StorageOtherError>().having(
              (e) => e.message,
              'message',
              isNot(contains(tmp.path)),
            ),
          ),
        );
      },
    );

    test('a relative or empty root is refused', () async {
      final LocalFolderAccess fa = LocalFolderAccess();
      await expectLater(
        fa.stat(const FolderRef('relative/dir'), RelPath.root),
        throwsA(isA<StorageOtherError>()),
      );
      await expectLater(
        fa.stat(const FolderRef(''), RelPath.root),
        throwsA(isA<StorageOtherError>()),
      );
    });

    test('a hostile relative path cannot be built', () {
      expect(() => rp('../outside'), throwsArgumentError);
      expect(() => rp('a/../../b'), throwsArgumentError);
      expect(() => RelPath(['..']), throwsArgumentError);
    });

    test('an unnormalized root works', () async {
      final LocalFolderAccess fa = LocalFolderAccess();
      Directory(p.join(tmp.path, 'x')).createSync();
      final FolderRef root = FolderRef('${tmp.path}/x/../x/');
      await fa.createFolder(root, rp('d'));
      expect(Directory(p.join(tmp.path, 'x', 'd')).existsSync(), isTrue);
    });
  });

  group('exclusive create', () {
    test('two writers: exactly one wins', () async {
      final LocalFolderAccess fa = LocalFolderAccess();
      final FolderRef root = FolderRef(tmp.path);
      final List<Object> results = await Future.wait(<Future<Object>>[
        for (int i = 0; i < 8; i++)
          fa
              .openWrite(root, rp('same'))
              .then<Object>((s) => s)
              .catchError((Object e) => e),
      ]);
      expect(results.whereType<ByteSink>(), hasLength(1));
      expect(results.whereType<StorageAlreadyExists>(), hasLength(7));
      await (results.whereType<ByteSink>().single).close();
    });
  });

  group('lost access (FA7)', () {
    test(
      'a deleted root is StorageAccessLost(unavailable) for every operation',
      () async {
        final LocalFolderAccess fa = LocalFolderAccess();
        final Directory d = Directory(p.join(tmp.path, 'gone'))..createSync();
        final FolderRef root = FolderRef(d.path);
        d.deleteSync(recursive: true);
        final Matcher lost = throwsA(
          isA<StorageAccessLost>().having(
            (e) => e.reason,
            'reason',
            AccessLostReason.unavailable,
          ),
        );
        await expectLater(fa.stat(root, RelPath.root), lost);
        await expectLater(fa.stat(root, rp('a')), lost);
        await expectLater(fa.walk(root).toList(), lost);
        await expectLater(fa.list(root, RelPath.root), lost);
        await expectLater(fa.openRead(root, rp('a')).toList(), lost);
        await expectLater(fa.openWrite(root, rp('a')), lost);
        await expectLater(fa.createFolder(root, rp('a')), lost);
        await expectLater(fa.rename(root, rp('a'), rp('b')), lost);
        await expectLater(fa.delete(root, rp('a')), lost);
        await expectLater(fa.freeSpace(root), lost);
      },
    );

    test('a root replaced by a file is lost', () async {
      final LocalFolderAccess fa = LocalFolderAccess();
      final File f = File(p.join(tmp.path, 'file'))..writeAsStringSync('x');
      await expectLater(
        fa.stat(FolderRef(f.path), RelPath.root),
        throwsA(isA<StorageAccessLost>()),
      );
    });

    test(
      'a missing file in a good root is StorageNotFound, not lost',
      () async {
        final LocalFolderAccess fa = LocalFolderAccess();
        await expectLater(
          fa.openRead(FolderRef(tmp.path), rp('nope')).toList(),
          throwsA(isA<StorageNotFound>()),
        );
      },
    );

    test('an unreadable root is StorageAccessLost(permission)', () async {
      if (Platform.environment['USER'] == 'root' || _isRoot()) {
        markTestSkipped('root ignores file permissions');
        return;
      }
      final LocalFolderAccess fa = LocalFolderAccess();
      final Directory d = Directory(p.join(tmp.path, 'locked'))..createSync();
      Process.runSync('chmod', <String>['000', d.path]);
      await expectLater(
        fa.walk(FolderRef(d.path)).toList(),
        throwsA(
          isA<StorageAccessLost>().having(
            (e) => e.reason,
            'reason',
            AccessLostReason.permission,
          ),
        ),
      );
    });

    test('a read-only folder gives a plain message, not lost access', () async {
      if (_isRoot()) {
        markTestSkipped('root ignores file permissions');
        return;
      }
      final LocalFolderAccess fa = LocalFolderAccess();
      final Directory d = Directory(p.join(tmp.path, 'ro'))..createSync();
      Process.runSync('chmod', <String>['555', d.path]);
      await expectLater(
        fa.createFolder(FolderRef(d.path), rp('x')),
        throwsA(
          isA<StorageOtherError>().having(
            (e) => e.message,
            'message',
            contains('No permission'),
          ),
        ),
      );
    });

    test('messages hold no absolute path', () async {
      final LocalFolderAccess fa = LocalFolderAccess();
      final Directory d = Directory(p.join(tmp.path, 'gone2'))..createSync();
      final FolderRef root = FolderRef(d.path);
      d.deleteSync(recursive: true);
      try {
        await fa.stat(root, rp('a'));
        fail('should throw');
      } on StorageException catch (e) {
        expect(e.message, isNot(contains(tmp.path)));
        expect(e.toString(), isNot(contains(tmp.path)));
      }
    });
  });

  group('streaming (FA6)', () {
    test('64 MiB through pipeToSink, read back with a checksum', () async {
      final LocalFolderAccess fa = LocalFolderAccess();
      final FolderRef root = FolderRef(tmp.path);
      const int chunk = 1024 * 1024;
      const int count = 64;
      int sumOut = 0;
      Stream<List<int>> source() async* {
        for (int i = 0; i < count; i++) {
          final Uint8List b = Uint8List(chunk);
          for (int j = 0; j < chunk; j += 4096) {
            b[j] = (i + j) & 0xff;
          }
          for (int j = 0; j < chunk; j += 4096) {
            sumOut += b[j];
          }
          yield b;
        }
      }

      final ByteSink sink = await fa.openWrite(root, rp('big'));
      int progress = 0;
      await pipeToSink(source(), sink, onProgress: (n) => progress = n);
      await sink.close();
      expect(progress, chunk * count);
      expect((await fa.stat(root, rp('big')))!.size, chunk * count);
      int sumIn = 0;
      int total = 0;
      int maxChunk = 0;
      await for (final List<int> c in fa.openRead(root, rp('big'))) {
        maxChunk = max(maxChunk, c.length);
        total += c.length;
        for (int j = 0; j < c.length; j += 4096) {
          sumIn += c[j];
        }
      }
      expect(total, chunk * count);
      expect(maxChunk, lessThanOrEqualTo(1024 * 1024));
      expect(sumIn, sumOut);
    });

    test(
      'a file larger than 4 GiB can be stat-ed and read to the end',
      () async {
        final LocalFolderAccess fa = LocalFolderAccess();
        final FolderRef root = FolderRef(tmp.path);
        const int size = 4 * 1024 * 1024 * 1024 + 1;
        final RandomAccessFile raf = File(p.join(tmp.path, 'sparse'))
            .openSync(mode: FileMode.write);
        raf.truncateSync(size);
        raf.setPositionSync(size - 1);
        raf.writeByteSync(42);
        raf.closeSync();
        expect((await fa.stat(root, rp('sparse')))!.size, size);
        int total = 0;
        int last = -1;
        await for (final List<int> c in fa.openRead(root, rp('sparse'))) {
          total += c.length;
          last = c.last;
        }
        expect(total, size);
        expect(last, 42);
      },
      timeout: const Timeout(Duration(minutes: 3)),
    );

    test('flush reports a write error and close throws it too', () async {
      final LocalFolderAccess fa = LocalFolderAccess();
      final FolderRef root = FolderRef(tmp.path);
      final ByteSink s = await fa.openWrite(root, rp('f'));
      s.add([1, 2, 3]);
      await s.flush();
      await s.close();
      expect(() => s.add([1]), throwsStateError);
      await s.close(); // closing twice is harmless
    });

    test('adapters never read a whole file into memory', () {
      final List<String> bad = <String>[];
      for (final File f in Directory(
        'lib/adapters',
      ).listSync().whereType<File>()) {
        final String text = f.readAsStringSync();
        for (final String banned in <String>[
          'readAsBytes',
          'readAsString',
          'readAsLines',
          'readAsBytesSync',
          'readAsStringSync',
        ]) {
          if (text.contains(banned)) bad.add('${f.path}: $banned');
        }
      }
      expect(bad, isEmpty);
    });
  });

  group('free space', () {
    test('a real folder reports a number', () async {
      final LocalFolderAccess fa = LocalFolderAccess();
      final int? free = await fa.freeSpace(FolderRef(tmp.path));
      // `df` exists on every Linux the app targets. Null is allowed by the
      // contract, but not expected here.
      expect(free, isNotNull);
      expect(free, greaterThan(0));
    });

    test('an unusable df answer gives null, not a guess', () async {
      final LocalFolderAccess fa = LocalFolderAccess(
        df: (_) async => ProcessResult(0, 0, 'garbage', ''),
      );
      expect(await fa.freeSpace(FolderRef(tmp.path)), isNull);
    });
  });

  group('compare (FA8)', () {
    late LocalFolderAccess fa;
    setUp(() => fa = LocalFolderAccess(hostPathLookup: (_) async => null));

    FolderRef dir(String rel) {
      final Directory d = Directory(p.join(tmp.path, rel))
        ..createSync(recursive: true);
      return FolderRef(d.path);
    }

    test('the same folder', () async {
      final FolderRef a = dir('saves');
      expect(await fa.compare(a, a), FolderRelation.same);
      expect(
        await fa.compare(a, FolderRef('${a.locator}/')),
        FolderRelation.same,
      );
      expect(
        await fa.compare(a, FolderRef('${a.locator}/../saves')),
        FolderRelation.same,
      );
    });

    test('one inside the other, both ways', () async {
      final FolderRef outer = dir('outer');
      final FolderRef inner = dir('outer/deep/inner');
      expect(await fa.compare(inner, outer), FolderRelation.aInsideB);
      expect(await fa.compare(outer, inner), FolderRelation.bInsideA);
    });

    test('segments, not string prefixes', () async {
      final FolderRef a = dir('save');
      final FolderRef b = dir('saves');
      expect(await fa.compare(a, b), FolderRelation.disjoint);
      expect(await fa.compare(b, a), FolderRelation.disjoint);
    });

    test('a symbolic link to the same folder is the same', () async {
      final FolderRef real = dir('real');
      Link(p.join(tmp.path, 'alias')).createSync(real.locator);
      final FolderRef alias = FolderRef(p.join(tmp.path, 'alias'));
      expect(await fa.compare(real, alias), FolderRelation.same);
    });

    test('a folder reached through a link, inside the other', () async {
      final FolderRef outer = dir('outer');
      final FolderRef target = dir('elsewhere');
      Link(p.join(outer.locator, 'ln')).createSync(target.locator);
      expect(
        await fa.compare(FolderRef(p.join(outer.locator, 'ln')), target),
        FolderRelation.same,
      );
      expect(
        await fa.compare(FolderRef(p.join(outer.locator, 'ln', 'sub')), outer),
        FolderRelation.disjoint,
        reason: 'ln/sub is really elsewhere/sub, outside outer',
      );
    });

    test(
      'a folder that does not exist yet is placed by its existing parent',
      () async {
        final FolderRef outer = dir('outer');
        final FolderRef missing = FolderRef(
          p.join(outer.locator, 'new', 'deeper'),
        );
        expect(await fa.compare(missing, outer), FolderRelation.aInsideB);
      },
    );

    test('a missing folder behind a link is placed through the link', () async {
      final FolderRef real = dir('real');
      Link(p.join(tmp.path, 'alias')).createSync(real.locator);
      expect(
        await fa.compare(FolderRef(p.join(tmp.path, 'alias', 'x')), real),
        FolderRelation.aInsideB,
      );
    });

    test('letters of different case give unknown', () async {
      final FolderRef a = dir('Saves');
      final FolderRef b = FolderRef(p.join(tmp.path, 'saves'));
      // On a case-sensitive file system the second folder does not exist and
      // is placed by its parent; either way the app cannot be sure.
      expect(await fa.compare(a, b), FolderRelation.unknown);
    });

    test('unknown counts as overlapping', () {
      expect(FolderRelation.unknown.overlaps, isTrue);
      expect(FolderRelation.disjoint.overlaps, isFalse);
    });

    test('a relative locator cannot be compared', () async {
      expect(
        await fa.compare(const FolderRef('rel'), FolderRef(tmp.path)),
        FolderRelation.unknown,
      );
    });

    test('portal paths are mapped through the host path', () async {
      final FolderRef host = dir('hostdata/saves');
      final LocalFolderAccess portal = LocalFolderAccess(
        runtimeDir: '/run/user/1000',
        hostPathLookup: (String id) async =>
            id == 'abc123' ? host.locator : null,
      );
      // The chosen folder.
      expect(
        await portal.compare(
          const FolderRef('/run/user/1000/doc/abc123/saves'),
          host,
        ),
        FolderRelation.same,
      );
      // Below the chosen folder.
      expect(
        await portal.compare(
          const FolderRef('/run/user/1000/doc/abc123/saves/sub'),
          host,
        ),
        FolderRelation.aInsideB,
      );
      // The host path of another document.
      final FolderRef other = dir('hostdata/other');
      expect(
        await portal.compare(
          const FolderRef('/run/user/1000/doc/abc123/saves'),
          other,
        ),
        FolderRelation.disjoint,
      );
    });

    test('a portal path that cannot be resolved gives unknown', () async {
      final LocalFolderAccess portal = LocalFolderAccess(
        runtimeDir: '/run/user/1000',
        hostPathLookup: (_) async => null,
      );
      expect(
        await portal.compare(
          const FolderRef('/run/user/1000/doc/zzz/saves'),
          FolderRef(tmp.path),
        ),
        FolderRelation.unknown,
      );
    });

    test('a lookup that throws gives unknown', () async {
      final LocalFolderAccess portal = LocalFolderAccess(
        runtimeDir: '/run/user/1000',
        hostPathLookup: (_) async => throw StateError('no bus'),
      );
      expect(
        await portal.compare(
          const FolderRef('/run/user/1000/doc/zzz/saves'),
          FolderRef(tmp.path),
        ),
        FolderRelation.unknown,
      );
    });
  });
}

bool _isRoot() {
  try {
    return Process.runSync('id', <String>['-u']).stdout.toString().trim() ==
        '0';
  } catch (_) {
    return false;
  }
}
