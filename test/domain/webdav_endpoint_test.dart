import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/domain/rules/webdav_endpoint.dart';

WebDavEndpoint ok(String url, [String? base]) {
  final EndpointResult r = parseWebDavEndpoint(url, base);
  expect(r, isA<EndpointValid>(), reason: '$url $base');
  return (r as EndpointValid).endpoint;
}

String bad(String url, [String? base]) {
  final EndpointResult r = parseWebDavEndpoint(url, base);
  expect(r, isA<EndpointInvalid>(), reason: '$url $base');
  return (r as EndpointInvalid).message;
}

void main() {
  group('parseWebDavEndpoint', () {
    test('host only gets a root path', () {
      expect(
        ok('https://dav.example.com').root.toString(),
        'https://dav.example.com/',
      );
    });
    test('path kept as typed, slash added', () {
      expect(
        ok('https://dav.example.com/remote.php/dav/files/me').root.path,
        '/remote.php/dav/files/me/',
      );
      expect(
        ok('https://dav.example.com/My%20Files/').root.path,
        '/My%20Files/',
      );
    });
    test('port is kept, host lower-cased, whitespace trimmed', () {
      expect(
        ok('  HTTPS://DAV.Example.com:8443/x/ ').root.toString(),
        'https://dav.example.com:8443/x/',
      );
    });
    test('IPv6 host keeps its brackets', () {
      expect(ok('https://[::1]:8443/').root.toString(), 'https://[::1]:8443/');
    });
    test('http is accepted and marked as unencrypted (webdav-tls)', () {
      final WebDavEndpoint e = ok('HTTP://NAS.local:5005/dav', 'Saves');
      expect(e.root.toString(), 'http://nas.local:5005/dav/');
      expect(e.isPlainHttp, isTrue);
      expect(e.origin, 'http://nas.local:5005');
      expect(
        e.urlFor(<String>['a b']).toString(),
        'http://nas.local:5005/dav/Saves/a%20b',
      );
      expect(ok('https://h').isPlainHttp, isFalse);
    });
    test('http follows the same rules as https', () {
      bad('http://me:pw@nas.local/');
      bad('http://nas.local/?a=1');
      bad('http://');
    });
    test('missing scheme and other schemes name both schemes', () {
      for (final String u in <String>[
        'dav.example.com',
        'ftp://h',
        'dav://h',
      ]) {
        expect(bad(u), allOf(contains('https://'), contains('http://')));
      }
      expect(bad(''), isNotEmpty);
      expect(bad('https://'), isNotEmpty);
    });
    test('user info is rejected without echoing it', () {
      final String m = bad('https://me:secret@dav.example.com/');
      expect(m, contains('user name'));
      expect(m, isNot(contains('secret')));
      bad('https://me@dav.example.com/');
      bad('https://@dav.example.com/');
    });
    test('"@" in the path is not user info', () {
      expect(
        ok('https://dav.example.com/remote.php/dav/files/alice@example.com/')
            .root
            .path,
        '/remote.php/dav/files/alice@example.com/',
      );
    });
    test('query and fragment are rejected', () {
      bad('https://dav.example.com/?a=1');
      bad('https://dav.example.com/#x');
      bad('https://dav.example.com/x?');
    });
    test('base path segments', () {
      expect(ok('https://h', 'Saves/My Games').basePath, <String>[
        'Saves',
        'My Games',
      ]);
      expect(ok('https://h', '/Saves//Games/').basePath, <String>[
        'Saves',
        'Games',
      ]);
      expect(ok('https://h', '').basePath, isEmpty);
      expect(ok('https://h', null).basePath, isEmpty);
      expect(ok('https://h', '100%').basePath, <String>['100%']);
    });
    test('dot segments in the base path are rejected', () {
      bad('https://h', 'a/../b');
      bad('https://h', './x');
      bad('https://h', '..');
    });
  });

  group('encodeSegment and urlFor', () {
    final List<String> names = <String>[
      'plain',
      'with space',
      'a#b',
      'a?b',
      '100%',
      'a+b',
      'a&b',
      'a;b=c',
      "it's (ok)!*",
      'café',
      '日本語',
      'save 😀.sav',
      '.hidden',
      'trail.',
      'a' * 255,
      '~tilde',
      'Ünï',
      '2025-01-12_14-30-05_handheld',
    ];

    test('only unreserved characters stay', () {
      expect(encodeSegment('a b'), 'a%20b');
      expect(encodeSegment('a+b'), 'a%2Bb');
      expect(encodeSegment('é'), '%C3%A9');
      expect(encodeSegment('😀'), '%F0%9F%98%80');
      expect(encodeSegment("'()*!"), '%27%28%29%2A%21');
      expect(encodeSegment('A-z0_9.~'), 'A-z0_9.~');
    });

    test('every name survives urlFor and Uri decoding', () {
      final WebDavEndpoint e = ok('https://h/dav', 'My Saves');
      for (final String n in names) {
        final Uri u = e.urlFor(<String>['g', n]);
        expect(u.hasQuery, isFalse, reason: n);
        expect(u.hasFragment, isFalse, reason: n);
        expect(u.pathSegments, <String>['dav', 'My Saves', 'g', n], reason: n);
        expect(decodeHref(u.path), <String>[
          'dav',
          'My Saves',
          'g',
          n,
        ], reason: n);
      }
    });

    test('trailing slash only for collections and the root', () {
      final WebDavEndpoint e = ok('https://h/dav/', 'b');
      expect(e.urlFor(<String>['x']).path, '/dav/b/x');
      expect(e.urlFor(<String>['x'], collection: true).path, '/dav/b/x/');
      expect(e.urlFor(const <String>[]).path, '/dav/b');
      final WebDavEndpoint r = ok('https://h/dav/');
      expect(r.urlFor(const <String>[]).path, '/dav/');
    });

    test('requestRootSegments joins the root path and the base path', () {
      expect(ok('https://h/a%20b/c', 'd e').requestRootSegments, <String>[
        'a b',
        'c',
        'd e',
      ]);
    });
  });

  group('decodeHref', () {
    test('absolute URLs contribute only their path', () {
      expect(decodeHref('https://x.example:99/a/b%20c/'), <String>['a', 'b c']);
      expect(decodeHref('http://internal/a'), <String>['a']);
      expect(decodeHref('https://only-host'), isEmpty);
    });
    test('lower-case hex, raw Unicode, plus signs', () {
      expect(decodeHref('/a%c3%a9/b+c'), <String>['aé', 'b+c']);
      expect(decodeHref('/日本/😀'), <String>['日本', '😀']);
    });
    test('malformed input gives null', () {
      expect(decodeHref('/a%zz'), isNull);
      expect(decodeHref('/a%2'), isNull);
      expect(decodeHref('/a%'), isNull);
      expect(decodeHref('/a%FF'), isNull);
      expect(decodeHref('/a%C3'), isNull);
    });
    test('query and fragment are cut, empty segments dropped', () {
      expect(decodeHref('/a//b/?x=1'), <String>['a', 'b']);
    });
    test('an encoded slash stays inside one segment', () {
      expect(decodeHref('/a%2Fb'), <String>['a/b']);
    });
  });

  group('webDavOrigin', () {
    final List<(String, String?)> cases = <(String, String?)>[
      ('https://Dav.Example.COM/x/', 'https://dav.example.com:443'),
      ('HTTPS://dav.example.com:443', 'https://dav.example.com:443'),
      ('http://nas.local/dav', 'http://nas.local:80'),
      ('http://nas.local:80/', 'http://nas.local:80'),
      ('https://nas.local:5006/a?b', 'https://nas.local:5006'),
      ('https://[::1]:8443/', 'https://[::1]:8443'),
      ('https://192.168.1.10/', 'https://192.168.1.10:443'),
      ('  https://h/  ', 'https://h:443'),
      ('ftp://h/', null),
      ('nas.local', null),
      ('', null),
      ('https://', null),
    ];
    for (final (String url, String? want) in cases) {
      test('"$url"', () => expect(webDavOrigin(url), want));
    }
    test('endpoint origin equals webDavOrigin of the URL', () {
      expect(ok('https://H:8443/p').origin, webDavOrigin('https://H:8443/p'));
    });
  });
}
