import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/adapters/portal_paths.dart';

void main() {
  group('parsePortalPath', () {
    final ok = <(String, String, String?, String, List<String>)>[
      (
        'chosen folder',
        '/run/user/1000/doc/abc123/saves',
        null,
        'abc123',
        ['saves'],
      ),
      (
        'below the chosen folder',
        '/run/user/1000/doc/abc123/saves/a/b',
        null,
        'abc123',
        ['saves', 'a', 'b'],
      ),
      ('another user ID', '/run/user/1001/doc/ff00/x', null, 'ff00', ['x']),
      (
        'XDG_RUNTIME_DIR elsewhere',
        '/var/run/u/doc/9a/x/y',
        '/var/run/u',
        '9a',
        ['x', 'y'],
      ),
      ('old flatpak mount', '/run/flatpak/doc/77/x', null, '77', ['x']),
      (
        'trailing slash and dots are normalized',
        '/run/user/1000/doc/abc/x/./y/',
        null,
        'abc',
        ['x', 'y'],
      ),
      (
        'dot dot that stays inside',
        '/run/user/1000/doc/abc/x/y/../z',
        null,
        'abc',
        ['x', 'z'],
      ),
    ];
    for (final (desc, path, rt, id, rest) in ok) {
      test(desc, () {
        final PortalPath? r = parsePortalPath(path, runtimeDir: rt);
        expect(r, isNotNull);
        expect(r!.documentId, id);
        expect(r.rest, rest);
      });
    }

    final no = <(String, String, String?)>[
      ('plain path', '/home/deck/Saves', null),
      ('relative', 'run/user/1000/doc/abc/x', null),
      ('the mount itself', '/run/user/1000/doc', null),
      ('only an ID', '/run/user/1000/doc/abc', null),
      ('ID with odd characters', '/run/user/1000/doc/a b/x', null),
      ('ID with a dash', '/run/user/1000/doc/a-b/x', null),
      ('uid is not a number', '/run/user/me/doc/abc/x', null),
      ('not under doc', '/run/user/1000/other/abc/x', null),
      ('dot dot out of the mount', '/run/user/1000/doc/abc/../../x', null),
      ('empty', '', null),
      ('a lookalike', '/home/run/user/1000/doc/abc/x', null),
    ];
    for (final (desc, path, rt) in no) {
      test('not a portal path: $desc', () {
        expect(parsePortalPath(path, runtimeDir: rt), isNull);
      });
    }
  });
}
