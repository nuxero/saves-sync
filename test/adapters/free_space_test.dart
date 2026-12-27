import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/adapters/free_space.dart';

void main() {
  group('parseDfAvailableBytes', () {
    final cases = <(String, String, int?)>[
      (
        'normal',
        'Filesystem     1024-blocks      Used Available Capacity Mounted on\n'
            '/dev/nvme0n1p5   244568380 120000000 112000000      52% /home\n',
        112000000 * 1024,
      ),
      (
        'mount point with spaces',
        'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
            '/dev/sdb1 1000 400 600 40% /run/media/deck/My Card\n',
        600 * 1024,
      ),
      (
        'file system name with spaces',
        'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
            '//nas/share name 1000 400 600 40% /mnt/nas\n',
        600 * 1024,
      ),
      (
        'capacity shown as a dash',
        'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
            'fuse 0 0 0 - /run/user/1000/doc\n',
        0,
      ),
      (
        'no data line',
        'Filesystem 1024-blocks Used Available Capacity Mounted on\n',
        null,
      ),
      ('empty', '', null),
      ('garbage', 'hello\nworld\n', null),
      (
        'header only different language is not needed',
        'Dateisystem 1024-Blöcke Benutzt Verfügbar Kapazität Eingehängt auf\n'
            '/dev/sda1 1000 400 600 40% /\n',
        600 * 1024,
      ),
      (
        'blank lines are skipped',
        '\nFilesystem 1024-blocks Used Available Capacity Mounted on\n\n/dev/x 10 4 6 40% /\n',
        6 * 1024,
      ),
    ];
    for (final (desc, text, want) in cases) {
      test(desc, () => expect(parseDfAvailableBytes(text), want));
    }
  });

  group('freeBytesViaDf', () {
    test('uses the runner and the parser', () async {
      String? asked;
      final int? n = await freeBytesViaDf(
        '/x',
        run: (String p) async {
          asked = p;
          return ProcessResult(1, 0, 'h\n/dev/x 10 4 6 40% /\n', '');
        },
      );
      expect(asked, '/x');
      expect(n, 6 * 1024);
    });
    test('a failing df gives null', () async {
      expect(
        await freeBytesViaDf(
          '/x',
          run: (_) async => ProcessResult(1, 1, '', 'bad'),
        ),
        isNull,
      );
    });
    test('a missing df gives null', () async {
      expect(
        await freeBytesViaDf(
          '/x',
          run: (_) async => throw const ProcessException('df', []),
        ),
        isNull,
      );
    });
    test('a hanging df gives null', () async {
      expect(
        await freeBytesViaDf(
          '/x',
          run: (_) async => throw TimeoutException('slow'),
        ),
        isNull,
      );
    });
  });
}
