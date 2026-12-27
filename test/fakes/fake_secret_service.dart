import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dbus/dbus.dart';

const String _svc = 'org.freedesktop.secrets';
const String _ifService = 'org.freedesktop.Secret.Service';
const String _ifCollection = 'org.freedesktop.Secret.Collection';
const String _ifItem = 'org.freedesktop.Secret.Item';
const String _ifSession = 'org.freedesktop.Secret.Session';
const String _ifPrompt = 'org.freedesktop.Secret.Prompt';
const String _collectionPath = '/org/freedesktop/secrets/collection/login';
final DBusObjectPath _noPrompt = DBusObjectPath('/');

/// What the fake does when asked to unlock a locked collection.
enum UnlockBehavior {
  /// `Unlock` unlocks at once and returns no prompt.
  silent,

  /// `Unlock` returns a prompt; the user accepts and the collection unlocks.
  promptAccept,

  /// `Unlock` returns a prompt; the user dismisses it.
  promptDismiss,

  /// `Unlock` returns a prompt that never completes (Game Mode).
  promptNever,
}

/// One item as the fake keeps it, for tests that search raw storage.
class FakeItem {
  FakeItem(this.label, this.attributes, this.secret, this.contentType);
  String label;
  Map<String, String> attributes;
  List<int> secret;
  String contentType;
}

/// A pure-Dart `org.freedesktop.secrets` on a private bus.
///
/// Speaks the real signatures of the Secret Service API: `OpenSession(sv)`,
/// `ReadAlias(s)`, `Unlock(ao)`, `Collection.CreateItem(a{sv}, (oayays), b)`,
/// `Collection.SearchItems(a{ss})`, `Item.GetSecret(o)`, `Item.Delete()`,
/// `Prompt.Prompt(s)` with the `Completed(bv)` signal.
class FakeSecretService {
  FakeSecretService._(this._tmp, this._server, this.address);

  final Directory _tmp;
  final DBusServer _server;
  final DBusAddress address;
  late DBusClient _client;

  // Switches.
  bool hasCollection = true;
  bool locked = false;
  UnlockBehavior unlockBehavior = UnlockBehavior.silent;
  Duration replyDelay = Duration.zero;

  /// When set, `CreateItem` and `GetSecret` fail with this D-Bus error name.
  String? failItemCallsWith;

  /// When true, `CreateItem` returns a prompt (the keyring locked again).
  bool createItemWantsPrompt = false;

  /// When true, `CreateItem` locks the collection and answers `IsLocked`
  /// (the keyring locked between the check and the write).
  bool createItemLocks = false;

  /// When true, `Item.Delete` returns a prompt and keeps the item.
  bool deleteWantsPrompt = false;

  /// When true, `CreateItem` reports success but stores a different secret,
  /// so a read-back check fails.
  bool corruptStoredSecret = false;

  // Observations.
  int sessionsOpened = 0;
  int sessionsClosed = 0;
  int promptCalls = 0;
  int promptDismissCalls = 0;
  int unlockCalls = 0;
  final List<String> calls = <String>[];

  /// Items by object path.
  final Map<String, FakeItem> items = <String, FakeItem>{};
  int _nextItem = 0;
  int _nextSession = 0;
  final Set<String> _sessions = <String>{};
  final List<DBusObject> _dynamic = <DBusObject>[];

  static Future<FakeSecretService> start({bool present = true}) async {
    final Directory tmp = Directory.systemTemp.createTempSync('fakess_');
    final DBusServer server = DBusServer();
    final DBusAddress address = await server.listenAddress(
      DBusAddress.unix(dir: tmp),
    );
    final FakeSecretService s = FakeSecretService._(tmp, server, address);
    s._client = DBusClient(address);
    await s._client.registerObject(_ServiceObject(s));
    await s._client.registerObject(_CollectionObject(s));
    if (present) await s.appear();
    return s;
  }

  /// A client on the fake's bus, for the code under test.
  DBusClient connect() => DBusClient(address);

  Future<void> appear() async {
    await _client.requestName(_svc);
  }

  Future<void> disappear() async {
    await _client.releaseName(_svc);
  }

  /// Adds an item as another application would, without our schema.
  Future<String> addForeignItem(
    Map<String, String> attributes,
    String secret,
  ) async {
    final String path = '$_collectionPath/${_nextItem++}';
    items[path] = FakeItem(
      'foreign',
      attributes,
      utf8.encode(secret),
      'text/plain',
    );
    await _registerDynamic(_ItemObject(this, DBusObjectPath(path)));
    return path;
  }

  Future<void> _registerDynamic(DBusObject o) async {
    _dynamic.add(o);
    await _client.registerObject(o);
  }

  Future<void> stop() async {
    await _client.close();
    await _server.close();
    _tmp.deleteSync(recursive: true);
  }

  /// All bytes the fake holds, as text, for leak tests.
  String dumpAll() {
    final StringBuffer b = StringBuffer();
    for (final MapEntry<String, FakeItem> e in items.entries) {
      b
        ..write(e.key)
        ..write(e.value.label)
        ..write(e.value.attributes)
        ..write(e.value.contentType);
    }
    return b.toString();
  }

  /// Item text for plain-text checks on everything except the secret value.
  Future<void> _delay() async {
    if (replyDelay > Duration.zero) await Future<void>.delayed(replyDelay);
  }
}

DBusMethodErrorResponse _err(String name) =>
    DBusMethodErrorResponse(name, <DBusValue>[DBusString('fake error')]);

DBusValue _secretStruct(String session, FakeItem item) =>
    DBusStruct(<DBusValue>[
      DBusObjectPath(session),
      DBusArray.byte(<int>[]),
      DBusArray.byte(item.secret),
      DBusString(item.contentType),
    ]);

class _ServiceObject extends DBusObject {
  _ServiceObject(this.f) : super(DBusObjectPath('/org/freedesktop/secrets'));
  final FakeSecretService f;

  @override
  Future<DBusMethodResponse> handleMethodCall(DBusMethodCall call) async {
    if (call.interface != _ifService) {
      return DBusMethodErrorResponse.unknownMethod();
    }
    f.calls.add(call.name);
    await f._delay();
    switch (call.name) {
      case 'OpenSession':
        if (call.values[0].asString() != 'plain') {
          return _err('org.freedesktop.DBus.Error.NotSupported');
        }
        f.sessionsOpened++;
        final String path =
            '/org/freedesktop/secrets/session/s${f._nextSession++}';
        f._sessions.add(path);
        await f._registerDynamic(_SessionObject(f, DBusObjectPath(path)));
        return DBusMethodSuccessResponse(<DBusValue>[
          DBusVariant(DBusString('')),
          DBusObjectPath(path),
        ]);
      case 'ReadAlias':
        if (call.values[0].asString() != 'default' || !f.hasCollection) {
          return DBusMethodSuccessResponse(<DBusValue>[_noPrompt]);
        }
        return DBusMethodSuccessResponse(<DBusValue>[
          DBusObjectPath(_collectionPath),
        ]);
      case 'Unlock':
        f.unlockCalls++;
        if (!f.locked) {
          return DBusMethodSuccessResponse(<DBusValue>[
            DBusArray.objectPath(<DBusObjectPath>[
              DBusObjectPath(_collectionPath),
            ]),
            _noPrompt,
          ]);
        }
        if (f.unlockBehavior == UnlockBehavior.silent) {
          f.locked = false;
          return DBusMethodSuccessResponse(<DBusValue>[
            DBusArray.objectPath(<DBusObjectPath>[
              DBusObjectPath(_collectionPath),
            ]),
            _noPrompt,
          ]);
        }
        final String path = '/org/freedesktop/secrets/prompt/p${f.unlockCalls}';
        await f._registerDynamic(_PromptObject(f, DBusObjectPath(path)));
        return DBusMethodSuccessResponse(<DBusValue>[
          DBusArray.objectPath(<DBusObjectPath>[]),
          DBusObjectPath(path),
        ]);
    }
    return DBusMethodErrorResponse.unknownMethod();
  }
}

class _PromptObject extends DBusObject {
  _PromptObject(this.f, DBusObjectPath path) : super(path);
  final FakeSecretService f;

  @override
  Future<DBusMethodResponse> handleMethodCall(DBusMethodCall call) async {
    if (call.interface != _ifPrompt) {
      return DBusMethodErrorResponse.unknownMethod();
    }
    if (call.name == 'Dismiss') {
      f.promptDismissCalls++;
      return DBusMethodSuccessResponse();
    }
    if (call.name != 'Prompt') return DBusMethodErrorResponse.unknownMethod();
    f.promptCalls++;
    switch (f.unlockBehavior) {
      case UnlockBehavior.promptAccept:
        f.locked = false;
        unawaited(
          Future<void>.delayed(
            const Duration(milliseconds: 20),
            () => emitSignal(_ifPrompt, 'Completed', <DBusValue>[
              DBusBoolean(false),
              DBusVariant(DBusArray.objectPath(<DBusObjectPath>[])),
            ]),
          ),
        );
      case UnlockBehavior.promptDismiss:
        unawaited(
          Future<void>.delayed(
            const Duration(milliseconds: 20),
            () => emitSignal(_ifPrompt, 'Completed', <DBusValue>[
              DBusBoolean(true),
              DBusVariant(DBusArray.objectPath(<DBusObjectPath>[])),
            ]),
          ),
        );
      case UnlockBehavior.silent:
      case UnlockBehavior.promptNever:
        break;
    }
    return DBusMethodSuccessResponse();
  }
}

class _SessionObject extends DBusObject {
  _SessionObject(this.f, DBusObjectPath path) : super(path);
  final FakeSecretService f;

  @override
  Future<DBusMethodResponse> handleMethodCall(DBusMethodCall call) async {
    if (call.interface == _ifSession && call.name == 'Close') {
      f.sessionsClosed++;
      f._sessions.remove(path.value);
      return DBusMethodSuccessResponse();
    }
    return DBusMethodErrorResponse.unknownMethod();
  }
}

class _ItemObject extends DBusObject {
  _ItemObject(this.f, DBusObjectPath path) : super(path);
  final FakeSecretService f;

  @override
  Future<DBusMethodResponse> handleMethodCall(DBusMethodCall call) async {
    if (call.interface != _ifItem) {
      return DBusMethodErrorResponse.unknownMethod();
    }
    f.calls.add('Item.${call.name}');
    await f._delay();
    final FakeItem? item = f.items[path.value];
    if (item == null) return _err('org.freedesktop.Secret.Error.NoSuchObject');
    if (f.locked) return _err('org.freedesktop.Secret.Error.IsLocked');
    switch (call.name) {
      case 'GetSecret':
        if (f.failItemCallsWith != null) return _err(f.failItemCallsWith!);
        final String session = call.values[0].asObjectPath().value;
        if (!f._sessions.contains(session)) {
          return _err('org.freedesktop.Secret.Error.NoSession');
        }
        return DBusMethodSuccessResponse(<DBusValue>[
          _secretStruct(session, item),
        ]);
      case 'Delete':
        if (f.deleteWantsPrompt) {
          return DBusMethodSuccessResponse(<DBusValue>[
            DBusObjectPath('/org/freedesktop/secrets/prompt/delete'),
          ]);
        }
        f.items.remove(path.value);
        return DBusMethodSuccessResponse(<DBusValue>[_noPrompt]);
    }
    return DBusMethodErrorResponse.unknownMethod();
  }
}

class _CollectionObject extends DBusObject {
  _CollectionObject(this.f) : super(DBusObjectPath(_collectionPath));
  final FakeSecretService f;

  @override
  Future<DBusMethodResponse> getProperty(String interface, String name) async {
    await f._delay();
    if (interface == _ifCollection && name == 'Locked') {
      return DBusGetPropertyResponse(DBusBoolean(f.locked));
    }
    return DBusMethodErrorResponse.unknownProperty();
  }

  Map<String, String> _attrs(DBusValue v) => v.asDict().map(
    (DBusValue k, DBusValue val) =>
        MapEntry<String, String>(k.asString(), val.asString()),
  );

  @override
  Future<DBusMethodResponse> handleMethodCall(DBusMethodCall call) async {
    if (call.interface != _ifCollection) {
      return DBusMethodErrorResponse.unknownMethod();
    }
    f.calls.add('Collection.${call.name}');
    await f._delay();
    if (f.locked) return _err('org.freedesktop.Secret.Error.IsLocked');
    switch (call.name) {
      case 'SearchItems':
        final Map<String, String> want = _attrs(call.values[0]);
        final List<DBusObjectPath> hits = <DBusObjectPath>[
          for (final MapEntry<String, FakeItem> e in f.items.entries)
            if (want.entries.every(
              (MapEntry<String, String> w) =>
                  e.value.attributes[w.key] == w.value,
            ))
              DBusObjectPath(e.key),
        ];
        return DBusMethodSuccessResponse(<DBusValue>[
          DBusArray.objectPath(hits),
        ]);
      case 'CreateItem':
        if (f.createItemLocks) {
          f.locked = true;
          return _err('org.freedesktop.Secret.Error.IsLocked');
        }
        if (f.failItemCallsWith != null) return _err(f.failItemCallsWith!);
        if (f.createItemWantsPrompt) {
          return DBusMethodSuccessResponse(<DBusValue>[
            _noPrompt,
            DBusObjectPath('/org/freedesktop/secrets/prompt/create'),
          ]);
        }
        final Map<DBusValue, DBusValue> props = call.values[0].asDict();
        String label = '';
        Map<String, String> attrs = <String, String>{};
        props.forEach((DBusValue k, DBusValue v) {
          final DBusValue inner = v.asVariant();
          if (k.asString() == '$_ifItem.Label') label = inner.asString();
          if (k.asString() == '$_ifItem.Attributes') attrs = _attrs(inner);
        });
        final List<DBusValue> secret = call.values[1].asStruct();
        final List<int> bytes = secret[2].asByteArray().toList();
        final String contentType = secret[3].asString();
        final bool replace = call.values[2].asBoolean();
        String? existing;
        for (final MapEntry<String, FakeItem> e in f.items.entries) {
          if (e.value.attributes.length == attrs.length &&
              attrs.entries.every(
                (MapEntry<String, String> a) =>
                    e.value.attributes[a.key] == a.value,
              )) {
            existing = e.key;
          }
        }
        final List<int> stored = f.corruptStoredSecret
            ? utf8.encode('corrupt')
            : bytes;
        String path;
        if (existing != null && replace) {
          path = existing;
          f.items[path] = FakeItem(label, attrs, stored, contentType);
        } else {
          path = '$_collectionPath/${f._nextItem++}';
          f.items[path] = FakeItem(label, attrs, stored, contentType);
          await f._registerDynamic(_ItemObject(f, DBusObjectPath(path)));
        }
        return DBusMethodSuccessResponse(<DBusValue>[
          DBusObjectPath(path),
          _noPrompt,
        ]);
    }
    return DBusMethodErrorResponse.unknownMethod();
  }
}
