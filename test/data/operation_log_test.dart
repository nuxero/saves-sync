import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/data/file_operation_log.dart';
import 'package:save_sync/data/in_memory_operation_log.dart';
import 'package:save_sync/domain/operation_log.dart';

void main() {
  group('redactText', () {
    final cases = <(String, String, String)>[
      (
        'Basic auth header',
        'Authorization: Basic dXNlcjpwYXNz',
        'Authorization: [REDACTED]',
      ),
      (
        'lowercase header with bearer',
        'authorization: bearer abc.def',
        'authorization: [REDACTED]',
      ),
      ('uppercase header', 'AUTHORIZATION: x', 'AUTHORIZATION: [REDACTED]'),
      (
        'proxy authorization',
        'Proxy-Authorization: Basic abc123XYZ=',
        'Proxy-Authorization: [REDACTED]',
      ),
      (
        'header in the middle of a sentence',
        'sent header Authorization: Bearer abc and more',
        'sent header Authorization: [REDACTED]',
      ),
      (
        'header with extra space before colon',
        'Authorization : secret',
        'Authorization: [REDACTED]',
      ),
      ('cookie header', 'Cookie: sid=1; other=2', 'Cookie: [REDACTED]'),
      (
        'set-cookie header',
        'Set-Cookie: sid=1; Path=/',
        'Set-Cookie: [REDACTED]',
      ),
      (
        'header on one line of several',
        'a\nAuthorization: x\nb',
        'a\nAuthorization: [REDACTED]\nb',
      ),
      (
        'windows line endings',
        'a\r\nAuthorization: x\r\nb',
        'a\r\nAuthorization: [REDACTED]\r\nb',
      ),
      (
        'bare bearer token',
        'token was Bearer abc123',
        'token was Bearer [REDACTED]',
      ),
      (
        'bare basic credential',
        'got Basic dXNlcjpwYXNz here',
        'got Basic [REDACTED] here',
      ),
      (
        'URL user info',
        'GET https://user:p%40ss@example.com/dav failed',
        'GET https://[REDACTED]@example.com/dav failed',
      ),
      ('URL user only', 'http://user@host/x', 'http://[REDACTED]@host/x'),
      ('two URLs', 'a://u:p@h b://x:y@z', 'a://[REDACTED]@h b://[REDACTED]@z'),
      (
        'password=value',
        'login password=hunter2 failed',
        'login password=[REDACTED] failed',
      ),
      ('Password: value', 'Password: hunter2', 'Password=[REDACTED]'),
      (
        'query token',
        'GET /x?access_token=abc&y=1',
        'GET /x?access_token=[REDACTED]&y=1',
      ),
      ('api key', 'api_key=abc123', 'api_key=[REDACTED]'),
      (
        'several in one string',
        'a password=1 b token=2',
        'a password=[REDACTED] b token=[REDACTED]',
      ),
      // Must stay unchanged
      (
        'plain sentence',
        'Network error while listing /saves',
        'Network error while listing /saves',
      ),
      (
        'the word password without a value',
        'The password was wrong',
        'The password was wrong',
      ),
      (
        'Basic as an ordinary word',
        'Basic settings are on',
        'Basic settings are on',
      ),
      (
        'URL without user info',
        'https://example.com/a@b',
        'https://example.com/a@b',
      ),
      ('email-like text', 'mail me@example.com', 'mail me@example.com'),
      ('empty', '', ''),
    ];
    for (final (desc, input, expected) in cases) {
      test(desc, () => expect(redactText(input), expected));
    }
  });

  group('redact fields', () {
    test('sensitive keys are hidden whatever the value', () {
      final r = redact('m', {
        'password': 'p',
        'Password': 'p',
        'Authorization': 'Basic x',
        'X-Auth-Token': 't',
        'apiKey': 'k',
        'client_secret': 's',
        'cookie': 'c',
        'credentials': 'c',
        'url': 'https://h/x',
        'username': 'me',
      });
      expect(r.fields['password'], redactedMark);
      expect(r.fields['Password'], redactedMark);
      expect(r.fields['Authorization'], redactedMark);
      expect(r.fields['X-Auth-Token'], redactedMark);
      expect(r.fields['apiKey'], redactedMark);
      expect(r.fields['client_secret'], redactedMark);
      expect(r.fields['cookie'], redactedMark);
      expect(r.fields['credentials'], redactedMark);
      expect(r.fields['url'], 'https://h/x');
      expect(r.fields['username'], 'me');
    });

    test('values of normal keys are still scrubbed', () {
      final r = redact('m', {'url': 'https://u:p@h/x'});
      expect(r.fields['url'], 'https://[REDACTED]@h/x');
    });
  });

  test('in-memory log: limit of zero or less returns nothing', () async {
    final log = InMemoryOperationLog();
    await log.add(LogLevel.info, 'op', 'a');
    expect(await log.read(limit: 0), isEmpty);
    expect(await log.read(limit: -3), isEmpty);
    expect(await log.read(limit: 5), hasLength(1));
  });

  group('FileOperationLog', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('log_test'));
    tearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    File file() => File('${dir.path}/operations.log');

    test('read is empty when nothing was logged', () async {
      expect(await FileOperationLog(dir).read(), isEmpty);
    });

    test('entries come back newest first with all fields', () async {
      var t = DateTime.utc(2025, 1, 1);
      final log = FileOperationLog(
        dir,
        now: () => t = t.add(const Duration(seconds: 1)),
      );
      await log.add(LogLevel.info, 'a', 'first', fields: {'k': 'v'});
      await log.add(LogLevel.error, 'b', 'second');
      final r = await log.read();
      expect(r.map((e) => e.message), ['second', 'first']);
      expect(r.last.fields, {'k': 'v'});
      expect(r.first.level, LogLevel.error);
      expect(r.first.operation, 'b');
      expect(r.first.time, DateTime.utc(2025, 1, 1, 0, 0, 2));
      expect(r.first.time.isUtc, isTrue);
    });

    test('limit returns the newest entries', () async {
      final log = FileOperationLog(dir);
      for (var i = 0; i < 5; i++) {
        await log.add(LogLevel.info, 'op', 'm$i');
      }
      expect((await log.read(limit: 2)).map((e) => e.message), ['m4', 'm3']);
    });

    test('survives a new instance (persisted)', () async {
      await FileOperationLog(dir).add(LogLevel.info, 'op', 'kept');
      expect((await FileOperationLog(dir).read()).single.message, 'kept');
    });

    test(
      'file stays under 1 MB across 10,000 appends and keeps the newest',
      () async {
        final log = FileOperationLog(dir);
        final msg = 'x' * 150;
        for (var i = 0; i < 10000; i++) {
          await log.add(LogLevel.info, 'op', '$i $msg', fields: {'i': '$i'});
          if (i % 1000 == 0) expect(file().lengthSync(), lessThan(1000000));
        }
        expect(file().lengthSync(), lessThan(1000000));
        final r = await FileOperationLog(dir).read();
        expect(r.first.message.startsWith('9999 '), isTrue);
        expect(r.length, lessThan(10000));
        // Contiguous newest entries: whole entries only, no gaps.
        for (var i = 0; i < r.length; i++) {
          expect(r[i].message.startsWith('${9999 - i} '), isTrue);
        }
      },
    );

    test('small cap drops whole old lines only', () async {
      final log = FileOperationLog(dir, maxBytes: 2000);
      for (var i = 0; i < 100; i++) {
        await log.add(LogLevel.info, 'op', 'entry-$i');
        expect(file().lengthSync(), lessThanOrEqualTo(2000));
      }
      final lines = file().readAsLinesSync();
      expect(lines.every((l) => l.startsWith('{') && l.endsWith('}')), isTrue);
      expect((await log.read()).first.message, 'entry-99');
    });

    test('an oversized entry is truncated and the cap still holds', () async {
      final log = FileOperationLog(dir);
      await log.add(
        LogLevel.info,
        'op',
        'y' * 500000,
        fields: {for (var i = 0; i < 50; i++) 'k$i': 'v' * 5000},
      );
      expect(file().lengthSync(), lessThan(FileOperationLog.maxEntryBytes + 1));
      final e = (await log.read()).single;
      expect(e.message.length, lessThan(2100));
    });

    test('unicode entries round trip and are counted in bytes', () async {
      final log = FileOperationLog(dir, maxBytes: 3000);
      for (var i = 0; i < 50; i++) {
        await log.add(LogLevel.info, 'op', 'ハデス 🎮 $i');
        expect(file().lengthSync(), lessThanOrEqualTo(3000));
      }
      expect((await log.read()).first.message, 'ハデス 🎮 49');
    });

    test('a damaged line is skipped on read', () async {
      final log = FileOperationLog(dir);
      await log.add(LogLevel.info, 'op', 'good1');
      file().writeAsStringSync('{"t":"2025', mode: FileMode.append);
      file().writeAsStringSync('\n', mode: FileMode.append);
      await FileOperationLog(dir).add(LogLevel.info, 'op', 'good2');
      file().writeAsBytesSync([0xff, 0xfe, 0x0a], mode: FileMode.append);
      expect((await log.read()).map((e) => e.message), ['good2', 'good1']);
    });

    test('concurrent adds do not interleave or get lost', () async {
      final log = FileOperationLog(dir);
      await Future.wait([
        for (var i = 0; i < 300; i++) log.add(LogLevel.info, 'op', 'm$i'),
      ]);
      final r = await log.read();
      expect(r, hasLength(300));
      expect(r.map((e) => e.message).toSet(), {
        for (var i = 0; i < 300; i++) 'm$i',
      });
      expect(r.map((e) => e.message).toList().reversed.toList(), [
        for (var i = 0; i < 300; i++) 'm$i',
      ]);
    });

    test('a write failure does not throw', () async {
      final missing = Directory('${dir.path}/gone/deeper');
      await FileOperationLog(missing).add(LogLevel.info, 'op', 'x');
      expect(await FileOperationLog(missing).read(), isEmpty);
    });

    test('a secret that straddles the input cut is still not logged', () async {
      // The cut at 16,384 characters lands inside the URL's password.
      final value = '${'x ' * 8185}https://u:SECRETPW@host/path';
      final log = FileOperationLog(dir);
      await log.add(LogLevel.error, 'op', value, fields: {'url': value});
      final text = file().readAsStringSync();
      expect(text, isNot(contains('SECR')));
      expect(text, isNot(contains('PW')));
    });

    test(
      'a secret late in a long but not cut value is still redacted',
      () async {
        final value = '${'x ' * 242}https://u:SECRETPW@host';
        final log = FileOperationLog(dir);
        await log.add(LogLevel.error, 'op', 'm', fields: {'url': value});
        expect(file().readAsStringSync(), isNot(contains('SECRET')));
      },
    );

    test('huge input is handled quickly', () async {
      final log = FileOperationLog(dir);
      final sw = Stopwatch()..start();
      await log.add(
        LogLevel.info,
        'op',
        'a.' * 400000,
        fields: {'k': 'y' * 600000},
      );
      expect(sw.elapsed, lessThan(const Duration(seconds: 5)));
    });

    test(
      'a crash fragment without a newline does not swallow the next entry',
      () async {
        file().writeAsStringSync('{"t":"2025');
        final log = FileOperationLog(dir);
        await log.add(LogLevel.info, 'app.start', 'first after crash');
        await log.add(LogLevel.info, 'op', 'second');
        expect((await log.read()).map((e) => e.message), [
          'second',
          'first after crash',
        ]);
      },
    );

    test('a file that ends with a newline gets no extra blank line', () async {
      await FileOperationLog(dir).add(LogLevel.info, 'op', 'a');
      await FileOperationLog(dir).add(LogLevel.info, 'op', 'b');
      expect(file().readAsLinesSync(), hasLength(2));
    });

    test('an entry never exceeds a small cap', () async {
      final log = FileOperationLog(dir, maxBytes: 600);
      for (var i = 0; i < 20; i++) {
        await log.add(
          LogLevel.info,
          'op$i',
          'z' * 2000,
          fields: {'k': 'v' * 400},
        );
        expect(file().lengthSync(), lessThanOrEqualTo(600));
      }
      expect((await log.read()).first.operation, 'op19');
    });

    test('a cap that is too small is rejected', () {
      expect(() => FileOperationLog(dir, maxBytes: 100), throwsArgumentError);
      expect(() => FileOperationLog(dir, maxBytes: 0), throwsArgumentError);
    });

    test('limit of zero or less returns nothing', () async {
      final log = FileOperationLog(dir);
      await log.add(LogLevel.info, 'op', 'a');
      expect(await log.read(limit: 0), isEmpty);
      expect(await log.read(limit: -1), isEmpty);
      expect(await log.read(limit: 1), hasLength(1));
    });

    test('keeps working after a failed append', () async {
      final log = FileOperationLog(dir);
      await log.add(LogLevel.info, 'op', 'before');
      // Make appends fail: replace the file by a folder.
      file().deleteSync();
      Directory(file().path).createSync();
      await log.add(LogLevel.info, 'op', 'lost');
      Directory(file().path).deleteSync();
      await log.add(LogLevel.info, 'op', 'after');
      expect((await log.read()).map((e) => e.message), ['after']);
    });

    test(
      'leak test: secrets never reach the file or the secondary sink',
      () async {
        final sink = <String>[];
        final log = FileOperationLog(dir, secondarySink: sink.add);
        const secrets = [
          'hunter2',
          'dXNlcjpwYXNzd29yZA==',
          'tok-abc-123',
          's3cr3t',
          'p%40ssw0rd',
          'sess=abc999',
        ];
        await log.add(
          LogLevel.error,
          'webdav',
          'Request failed: Authorization: Basic dXNlcjpwYXNzd29yZA==',
          fields: {
            'password': 'hunter2',
            'Authorization': 'Basic dXNlcjpwYXNzd29yZA==',
            'X-Token': 'tok-abc-123',
            'client_secret': 's3cr3t',
            'url': 'https://me:p%40ssw0rd@nas.example/dav',
            'note': 'Cookie: sess=abc999',
          },
        );
        await log.add(
          LogLevel.warning,
          'x',
          'GET https://me:p%40ssw0rd@nas.example/dav?token=tok-abc-123 password=hunter2',
        );
        final onDisk = file().readAsStringSync();
        for (final s in secrets) {
          expect(onDisk, isNot(contains(s)), reason: s);
          expect(sink.join('\n'), isNot(contains(s)), reason: s);
        }
        expect(sink, hasLength(2));
        expect(sink.first, contains('nas.example'));
      },
    );
  });
}
