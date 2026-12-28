import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:save_sync/adapters/webdav_http.dart';
import 'package:save_sync/adapters/webdav_storage.dart';
import 'package:save_sync/domain/operation_log.dart';
import 'package:save_sync/platform/connection_test.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

import '../fakes/webdav_harness.dart';

const String _pw = 'pw-SENTINEL-4c1d';
const String _user = 'user-SENTINEL-9e2f';

/// Keeps entries exactly as written, so the test sees what the code logged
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
  test(
    'no password, user name or header in any log, message or cause',
    () async {
      final DavHarness h = await DavHarness.start(
        username: _user,
        password: _pw,
      );
      addTearDown(h.close);
      h.server.echoAuthInErrorBody = true;
      final _RawLog log = _RawLog();
      const DavLimits fast = DavLimits(
        headers: Duration(milliseconds: 300),
        putReply: Duration(milliseconds: 300),
        downloadStall: Duration(milliseconds: 300),
        cleanup: Duration(milliseconds: 300),
      );
      final WebDavStorage s = h.make(base: 'b', log: log, limits: fast);
      await h.secrets.writePassword('r1', _pw);

      final List<String> texts = <String>[];
      void collect(Object e) {
        texts.add(e.toString());
        if (e is StorageException) {
          texts
            ..add(e.message)
            ..add('${e.cause}');
        }
      }

      Future<void> run(Future<Object?> Function() f) async {
        try {
          await f();
        } catch (e) {
          collect(e);
        }
      }

      final RelPath f = RelPath(['f']);
      Future<void> everything() async {
        await run(() => s.list(RelPath.root));
        await run(() => s.stat(f));
        await run(() => s.createFolder(RelPath(['d'])));
        await run(
          () => s.upload(f, Stream<List<int>>.value(<int>[1, 2]), length: 2),
        );
        await run(() => s.download(f).drain<Object?>());
        await run(() => s.rename(f, RelPath(['g'])));
        await run(() => s.delete(RelPath(['g'])));
        await run(() => testRemoteStorage(s));
        await run(
          () => s.upload(f, Stream<List<int>>.value(<int>[1, 2]), length: 5),
        );
      }

      await everything();
      for (final int code in <int>[
        207,
        301,
        400,
        401,
        403,
        404,
        405,
        409,
        412,
        413,
        423,
        500,
        501,
        503,
        507,
      ]) {
        h.server
          ..clearFaults()
          ..forceStatus('PROPFIND', code)
          ..forceStatus('MKCOL', code)
          ..forceStatus('PUT', code)
          ..forceStatus('GET', code)
          ..forceStatus('MOVE', code)
          ..forceStatus('DELETE', code, body: 'echo $code');
        await h.secrets.writePassword('r1', _pw);
        await everything();
      }
      // Network faults.
      h.server
        ..clearFaults()
        ..dropPutAfter(10)
        ..dropGetAfter(1)
        ..stall('PROPFIND');
      h.server.putFile(['b', 'f'], List<int>.filled(100, 1));
      await everything();
      // No password and a wrong password.
      await h.secrets.deletePassword('r1');
      h.server.clearFaults();
      await everything();
      await h.secrets.writePassword('r1', 'wrong');
      await everything();

      final String joined = <String>[...texts, ...log.lines].join('\n');
      final String basic = base64.encode(utf8.encode('$_user:$_pw'));
      expect(texts.length, greaterThan(50), reason: 'the test hit many errors');
      expect(log.lines, isNotEmpty);
      expect(joined, isNot(contains(_pw)));
      expect(joined, isNot(contains(_user)));
      expect(joined, isNot(contains(basic)));
      expect(joined.toLowerCase(), isNot(contains('authorization')));
      expect(joined.toLowerCase(), isNot(contains('basic ')));
    },
  );

  test('adapters never read a whole body into memory', () {
    final List<String> bad = <String>[];
    for (final File f
        in Directory('lib/adapters')
            .listSync()
            .whereType<File>()
            .where((File x) => p.basename(x.path).startsWith('webdav_'))) {
      final String text = f.readAsStringSync();
      for (final String banned in <String>[
        'consolidateHttpClientResponseBytes',
        'readAsBytes',
        'readAsString',
        'BytesBuilder',
        '.toBytes(',
        'transform(utf8.decoder)',
      ]) {
        if (text.contains(banned)) bad.add('${f.path}: $banned');
      }
    }
    expect(bad, isEmpty);
  });
}
