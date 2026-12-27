import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/adapters/portal_paths.dart';

/// Plays `org.freedesktop.portal.Documents` with the real signature of `Info`:
/// `Info(s doc_id) -> (ay path, a{sas} apps)`.
class _FakePortal extends DBusObject {
  _FakePortal(this.paths)
    : super(DBusObjectPath('/org/freedesktop/portal/documents'));
  final Map<String, List<int>> paths;
  final List<String> asked = <String>[];

  @override
  Future<DBusMethodResponse> handleMethodCall(DBusMethodCall call) async {
    if (call.interface != 'org.freedesktop.portal.Documents' ||
        call.name != 'Info') {
      return DBusMethodErrorResponse.unknownMethod();
    }
    final String id = call.values[0].asString();
    asked.add(id);
    final List<int>? path = paths[id];
    if (path == null) {
      return DBusMethodErrorResponse(
        'org.freedesktop.portal.Error.NotFound',
        <DBusValue>[DBusString('No such document')],
      );
    }
    return DBusMethodSuccessResponse(<DBusValue>[
      DBusArray.byte(path),
      DBusDict(DBusSignature('s'), DBusSignature('as'), <DBusValue, DBusValue>{
        DBusString('org.example.App'): DBusArray.string(<String>[
          'read',
          'write',
        ]),
      }),
    ]);
  }
}

void main() {
  late Directory tmp;
  late DBusServer server;
  late DBusAddress address;
  late DBusClient portalClient;
  late _FakePortal portal;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('dbus_');
    server = DBusServer();
    address = await server.listenAddress(DBusAddress.unix(dir: tmp));
    portal = _FakePortal(<String, List<int>>{
      'abc123': <int>[
        ...'/home/deck/Saves/hades'.codeUnits,
        0,
      ], // NUL-terminated
      'utf8': <int>[
        ...'/home/deck/Spiele/Köln'.codeUnits.expand(
          (c) => c < 128 ? [c] : [0xC3, 0xB6],
        ),
        0,
      ],
      'empty': <int>[0],
    });
    portalClient = DBusClient(address);
    await portalClient.registerObject(portal);
    await portalClient.requestName('org.freedesktop.portal.Documents');
  });
  tearDown(() async {
    await portalClient.close();
    await server.close();
    tmp.deleteSync(recursive: true);
  });

  test('reads the host path of a document and drops the NUL', () async {
    final HostPathLookup lookup = dbusHostPathLookup(
      connect: () => DBusClient(address),
    );
    expect(await lookup('abc123'), '/home/deck/Saves/hades');
    expect(portal.asked, ['abc123']);
  });

  test('an unknown document gives null', () async {
    final HostPathLookup lookup = dbusHostPathLookup(
      connect: () => DBusClient(address),
    );
    expect(await lookup('nope'), isNull);
  });

  test('an empty answer gives null', () async {
    final HostPathLookup lookup = dbusHostPathLookup(
      connect: () => DBusClient(address),
    );
    expect(await lookup('empty'), isNull);
  });

  test('no bus gives null, not an exception', () async {
    final HostPathLookup lookup = dbusHostPathLookup(
      connect: () => DBusClient(DBusAddress.unix(path: '${tmp.path}/nothing')),
    );
    expect(await lookup('abc123'), isNull);
  });

  test('a failure to create the client gives null', () async {
    final HostPathLookup lookup = dbusHostPathLookup(
      connect: () => throw StateError('no session bus'),
    );
    expect(await lookup('abc123'), isNull);
  });

  test('no portal on the bus gives null', () async {
    await portalClient.releaseName('org.freedesktop.portal.Documents');
    final HostPathLookup lookup = dbusHostPathLookup(
      connect: () => DBusClient(address),
    );
    expect(await lookup('abc123'), isNull);
  });
}
