import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/domain/models/app_config.dart';
import 'package:save_sync/domain/models/certificate.dart';
import 'package:save_sync/domain/models/device_settings.dart';
import 'package:save_sync/domain/models/game.dart';
import 'package:save_sync/domain/models/remote.dart';

void main() {
  const dav = WebDavRemote(
    id: 'r1',
    name: 'NAS',
    url: 'https://nas.example/dav',
    basePath: '/saves',
    username: 'me',
  );
  const folder = StorageFolderRemote(
    id: 'r2',
    name: 'SSD',
    folder: '/mnt/ssd/saves',
  );
  const game = Game(
    id: 'g1',
    label: 'Hades',
    remoteId: 'r1',
    targetFolder: '/home/deck/hades',
    keepLastSnapshots: 5,
  );

  group('JSON round trip', () {
    final cases = <(String, Object, Map<String, Object?> Function(Object))>[
      ('WebDavRemote', dav, (o) => (o as Remote).toJson()),
      ('StorageFolderRemote', folder, (o) => (o as Remote).toJson()),
      ('Game', game, (o) => (o as Game).toJson()),
      (
        'Game without limit',
        game.copyWith(label: 'X').copyWith(),
        (o) => (o as Game).toJson(),
      ),
      (
        'DeviceSettings',
        const DeviceSettings(deviceName: 'deck'),
        (o) => (o as DeviceSettings).toJson(),
      ),
      (
        'DeviceSettings unset',
        const DeviceSettings(),
        (o) => (o as DeviceSettings).toJson(),
      ),
    ];
    for (final (desc, value, toJson) in cases) {
      test(desc, () {
        final json =
            jsonDecode(jsonEncode(toJson(value))) as Map<String, Object?>;
        final Object back = switch (value) {
          Remote() => Remote.fromJson(json),
          Game() => Game.fromJson(json),
          _ => DeviceSettings.fromJson(json),
        };
        expect(back, value);
        expect(back.hashCode, value.hashCode);
      });
    }

    test('WebDAV remote without base path', () {
      const r = WebDavRemote(
        id: 'a',
        name: 'n',
        url: 'http://h',
        username: 'u',
      );
      expect(Remote.fromJson(r.toJson()), r);
    });
  });

  group('Remote.fromJson errors', () {
    final cases = <(String, Map<String, Object?>)>[
      ('unknown type', {'id': 'a', 'name': 'n', 'type': 'ftp'}),
      ('missing type', {'id': 'a', 'name': 'n'}),
      ('type is not a string', {'id': 'a', 'name': 'n', 'type': 3}),
      (
        'webdav without url',
        {'id': 'a', 'name': 'n', 'type': 'webdav', 'username': 'u'},
      ),
      (
        'webdav without username',
        {'id': 'a', 'name': 'n', 'type': 'webdav', 'url': 'u'},
      ),
      (
        'storage folder without folder',
        {'id': 'a', 'name': 'n', 'type': 'storageFolder'},
      ),
      (
        'id is a number',
        {'id': 1, 'name': 'n', 'type': 'storageFolder', 'folder': 'f'},
      ),
    ];
    for (final (desc, json) in cases) {
      test(
        desc,
        () => expect(() => Remote.fromJson(json), throwsFormatException),
      );
    }
  });

  group('Game.fromJson', () {
    test('missing optional limit is null', () {
      final g = Game.fromJson({
        'id': 'g',
        'label': 'l',
        'remoteId': 'r',
        'targetFolder': 't',
      });
      expect(g.keepLastSnapshots, isNull);
    });
    test('missing required field throws', () {
      expect(
        () => Game.fromJson({'id': 'g', 'label': 'l', 'remoteId': 'r'}),
        throwsFormatException,
      );
    });
    test('limit of wrong type throws', () {
      expect(
        () => Game.fromJson({
          'id': 'g',
          'label': 'l',
          'remoteId': 'r',
          'targetFolder': 't',
          'keepLastSnapshots': '5',
        }),
        throwsFormatException,
      );
    });
    test('unknown keys are ignored', () {
      final g = Game.fromJson({
        'id': 'g',
        'label': 'l',
        'remoteId': 'r',
        'targetFolder': 't',
        'future': 1,
      });
      expect(g.id, 'g');
    });
  });

  test('games refer to remotes by ID only', () {
    expect(game.remoteId, dav.id);
    expect(game.toJson().containsKey('remote'), isFalse);
  });

  test('no remote JSON contains a password key', () {
    for (final r in <Remote>[dav, folder]) {
      expect(jsonEncode(r.toJson()).toLowerCase(), isNot(contains('password')));
    }
  });

  test('Remote types', () {
    expect(dav.type, RemoteType.webdav);
    expect(folder.type, RemoteType.storageFolder);
  });

  group('AppConfig', () {
    test('round trip', () {
      final c = AppConfig(
        device: const DeviceSettings(deviceName: 'deck'),
        remotes: [dav, folder],
        games: [game],
      );
      expect(
        AppConfig.fromJson(
          jsonDecode(jsonEncode(c.toJson())) as Map<String, Object?>,
        ),
        c,
      );
    });
    test('empty document gives empty config', () {
      expect(AppConfig.fromJson({}), AppConfig.empty);
    });
    test('lists are unmodifiable', () {
      expect(() => AppConfig.empty.games.add(game), throwsUnsupportedError);
    });
    test('wrong section type throws', () {
      expect(() => AppConfig.fromJson({'games': 'x'}), throwsFormatException);
      expect(
        () => AppConfig.fromJson({
          'remotes': [1],
        }),
        throwsFormatException,
      );
    });
    test('equality considers contents', () {
      expect(AppConfig(games: [game]) == AppConfig(games: [game]), isTrue);
      expect(AppConfig(games: [game]) == AppConfig.empty, isFalse);
    });
  });

  group('WebDavRemote trust fields (webdav-tls)', () {
    final CertificateInfo cert = CertificateInfo(
      sha256: 'ab' * 32,
      subject: '/CN=nas',
      issuer: '/CN=nas',
      notBefore: DateTime.utc(2025),
      notAfter: DateTime.utc(2030),
    );
    const WebDavRemote https = WebDavRemote(
      id: 'r1',
      name: 'NAS',
      url: 'https://nas.local:5006/dav',
      username: 'me',
    );
    const WebDavRemote http = WebDavRemote(
      id: 'r2',
      name: 'NAS',
      url: 'http://nas.local:5005/dav',
      username: 'me',
    );

    test('JSON round trip with both fields set', () {
      final WebDavRemote pinned = https.trustCertificate(cert);
      final WebDavRemote confirmed = http.confirmPlainHttp();
      for (final WebDavRemote r in <WebDavRemote>[pinned, confirmed]) {
        final json = jsonDecode(jsonEncode(r.toJson())) as Map<String, Object?>;
        expect(Remote.fromJson(json), r);
        expect(Remote.fromJson(json).hashCode, r.hashCode);
      }
      expect(pinned.toJson()['trustedCertificate'], isA<Map>());
      expect(
        confirmed.toJson()['plainHttpConfirmedFor'],
        'http://nas.local:5005',
      );
    });
    test('a version 1 remote (no new keys) reads with no trust', () {
      final r = Remote.fromJson(<String, Object?>{
        'id': 'a',
        'type': 'webdav',
        'name': 'n',
        'url': 'https://h/',
        'username': 'u',
      }) as WebDavRemote;
      expect(r.trustedCertificate, isNull);
      expect(r.plainHttpConfirmedFor, isNull);
    });
    test('a malformed pin is a FormatException', () {
      expect(
        () => Remote.fromJson(<String, Object?>{
          ...https.toJson(),
          'trustedCertificate': <String, Object?>{'sha256': 'x'},
        }),
        throwsFormatException,
      );
      expect(
        () => Remote.fromJson(<String, Object?>{
          ...https.toJson(),
          'trustedCertificate': 'pin',
        }),
        throwsFormatException,
      );
    });
    test('plainHttpConfirmed only for the confirmed origin', () {
      expect(http.plainHttpConfirmed, isFalse);
      final WebDavRemote c = http.confirmPlainHttp();
      expect(c.plainHttpConfirmed, isTrue);
      expect(c.isPlainHttp, isTrue);
      expect(https.confirmPlainHttp(), https);
      expect(https.plainHttpConfirmed, isFalse);
    });
    test('activePin only for https with the pin origin', () {
      expect(https.activePin, isNull);
      final WebDavRemote p = https.trustCertificate(cert);
      expect(p.activePin?.sha256, cert.sha256);
      expect(p.activePin?.origin, 'https://nas.local:5006');
      expect(p.withoutTrustedCertificate().activePin, isNull);
      expect(p.withoutTrustedCertificate().trustedCertificate, isNull);
    });
    test('trusting a certificate for http:// throws', () {
      expect(() => http.trustCertificate(cert), throwsStateError);
      const WebDavRemote broken = WebDavRemote(
        id: 'x',
        name: 'n',
        url: 'not a url',
        username: 'u',
      );
      expect(() => broken.trustCertificate(cert), throwsStateError);
    });
    test('copyWith keeps trust for a path change', () {
      final WebDavRemote p = https.trustCertificate(cert);
      final WebDavRemote moved = p.copyWith(
        url: 'https://NAS.local:5006/other',
        basePath: 'x',
        name: 'n2',
      );
      expect(moved.activePin, p.activePin);
      final WebDavRemote c = http.confirmPlainHttp();
      expect(
        c.copyWith(url: 'http://nas.local:5005/x').plainHttpConfirmed,
        isTrue,
      );
      expect(
        p.copyWith(name: 'only the name'),
        isA<WebDavRemote>().having(
          (r) => r.trustedCertificate,
          'pin',
          p.trustedCertificate,
        ),
      );
    });
    test('copyWith drops trust for another host, port or scheme', () {
      final WebDavRemote p = https.trustCertificate(cert);
      for (final String u in <String>[
        'https://nas2.local:5006/dav',
        'https://nas.local:5007/dav',
        'https://nas.local/dav',
        'http://nas.local:5006/dav',
      ]) {
        final WebDavRemote m = p.copyWith(url: u);
        expect(m.trustedCertificate, isNull, reason: u);
        expect(m.activePin, isNull, reason: u);
      }
      final WebDavRemote c = http.confirmPlainHttp();
      for (final String u in <String>[
        'http://nas2.local:5005/dav',
        'http://nas.local/dav',
        'https://nas.local:5005/dav',
      ]) {
        final WebDavRemote m = c.copyWith(url: u);
        expect(m.plainHttpConfirmedFor, isNull, reason: u);
        expect(m.plainHttpConfirmed, isFalse, reason: u);
      }
    });
    test('a stale pin in the file is inert', () {
      final WebDavRemote stale = WebDavRemote(
        id: 'r',
        name: 'n',
        url: 'https://other.host/',
        username: 'u',
        trustedCertificate: CertificatePin.of(cert, origin: 'https://nas:443'),
        plainHttpConfirmedFor: 'http://other.host:80',
      );
      expect(stale.activePin, isNull);
      expect(stale.plainHttpConfirmed, isFalse);
    });
    test('pins hold no password', () {
      final WebDavRemote p = https.trustCertificate(cert);
      expect(jsonEncode(p.toJson()).toLowerCase(), isNot(contains('password')));
      expect(jsonEncode(p.toJson()), isNot(contains('PRIVATE KEY')));
    });
  });

  group('copyWith never activates stale trust (review)', () {
    final CertificatePin pinForA = CertificatePin(
      origin: 'https://a.local:443',
      sha256: 'ef' * 32,
      subject: 's',
      issuer: 'i',
      notAfter: DateTime.utc(2030),
    );
    final WebDavRemote stale = WebDavRemote(
      id: 'r',
      name: 'n',
      url: 'https://b.local/',
      username: 'u',
      trustedCertificate: pinForA,
    );
    const WebDavRemote staleHttp = WebDavRemote(
      id: 'r',
      name: 'n',
      url: 'http://b.local/',
      username: 'u',
      plainHttpConfirmedFor: 'http://a.local:80',
    );

    test('moving to the origin of a stale pin drops it', () {
      expect(stale.activePin, isNull);
      final WebDavRemote moved = stale.copyWith(url: 'https://a.local/dav');
      expect(moved.trustedCertificate, isNull);
      expect(moved.activePin, isNull);
    });
    test('moving to the origin of a stale confirmation drops it', () {
      expect(staleHttp.plainHttpConfirmed, isFalse);
      final WebDavRemote moved = staleHttp.copyWith(url: 'http://a.local/');
      expect(moved.plainHttpConfirmedFor, isNull);
      expect(moved.plainHttpConfirmed, isFalse);
    });
    test('a same-origin edit of a stale remote keeps it inactive', () {
      final WebDavRemote edited = stale.copyWith(url: 'https://b.local/x');
      expect(edited.activePin, isNull);
    });
  });
}
