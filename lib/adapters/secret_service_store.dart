/// Passwords in the desktop keyring through the Secret Service API on the
/// D-Bus session bus (spec secret-store, design 7, decisions D2 to D4).
///
/// Pure Dart, no libsecret. One item per remote in the `default` collection,
/// with the attributes `xdg:schema` and `remote-id`. A collection is never
/// created, and items without our schema are never touched.
library;

import 'dart:async';
import 'dart:convert';

import 'package:dbus/dbus.dart';

import '../platform/secret_exception.dart';
import '../platform/secret_store.dart';
import 'serial_runner.dart';

const String secretServiceName = 'org.freedesktop.secrets';
const String secretSchema = 'dev.hectorzelaya.save_sync.RemotePassword';
const String secretItemLabel = 'Save Sync remote password';

const String _ifService = 'org.freedesktop.Secret.Service';
const String _ifCollection = 'org.freedesktop.Secret.Collection';
const String _ifItem = 'org.freedesktop.Secret.Item';
const String _ifSession = 'org.freedesktop.Secret.Session';
const String _ifPrompt = 'org.freedesktop.Secret.Prompt';
const String _rootPath = '/org/freedesktop/secrets';

/// State of the Secret Service (SS4.4).
enum SecretServiceState { available, locked, missing }

class _NoService implements Exception {
  const _NoService();
}

class _Locked implements Exception {
  const _Locked();
}

/// A probed collection, valid for one client.
class _Probe {
  _Probe(this.state, [this.collection]);
  final SecretServiceState state;
  final DBusObjectPath? collection;
}

class SecretServiceStore implements SecretStore {
  /// [connect] makes a client for the session bus and exists for tests.
  SecretServiceStore({
    DBusClient Function()? connect,
    this.promptTimeout = const Duration(seconds: 5),
    this.callTimeout = const Duration(seconds: 3),
    this.stateTtl = const Duration(seconds: 2),
    DateTime Function()? now,
  }) : _connect = connect ?? DBusClient.session,
       _now = now ?? DateTime.now;

  final DBusClient Function() _connect;
  final Duration promptTimeout;
  final Duration callTimeout;
  final Duration stateTtl;
  final DateTime Function() _now;
  final SerialRunner _runner = SerialRunner();

  bool _promptUsed = false;
  SecretServiceState? _cached;
  DateTime _cachedAt = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  SecretBackend get backend => SecretBackend.libsecret;

  /// The state of the Secret Service. Reuses a result younger than [stateTtl].
  /// Asks the user to unlock at most once per run, and only when
  /// [allowPrompt] is true (D3).
  Future<SecretServiceState> check({bool allowPrompt = true}) {
    final SecretServiceState? c = _cached;
    if (c != null && _now().difference(_cachedAt) < stateTtl) {
      // A locked result is worth a fresh look only when a prompt is allowed
      // and has not been used yet.
      if (!(c == SecretServiceState.locked && allowPrompt && !_promptUsed)) {
        return Future<SecretServiceState>.value(c);
      }
    }
    return _runner.run(() async {
      final DBusClient? client = _tryConnect();
      if (client == null) return _remember(SecretServiceState.missing);
      try {
        final _Probe p = await _probe(client, allowPrompt: allowPrompt);
        return _remember(p.state);
      } catch (_) {
        return _remember(SecretServiceState.missing);
      } finally {
        await _close(client);
      }
    });
  }

  /// Allows one more unlock prompt, then checks (SS6.9).
  Future<SecretServiceState> retryUnlock() {
    _promptUsed = false;
    _cached = null;
    return check();
  }

  SecretServiceState _remember(SecretServiceState s) {
    _cached = s;
    _cachedAt = _now();
    return s;
  }

  // ---- SecretStore ----

  @override
  Future<String?> readPassword(String remoteId) => _op((c, col, session) async {
    final List<DBusObjectPath> hits = await _search(c, col, remoteId);
    for (final DBusObjectPath item in hits) {
      final DBusMethodSuccessResponse r = await _call(
        c,
        item,
        _ifItem,
        'GetSecret',
        <DBusValue>[session],
      );
      final List<DBusValue> secret = r.returnValues[0].asStruct();
      return utf8.decode(secret[2].asByteArray().toList());
    }
    return null;
  });

  @override
  Future<void> writePassword(String remoteId, String password) =>
      _op((c, col, session) async {
        final DBusMethodSuccessResponse r = await _call(
          c,
          col,
          _ifCollection,
          'CreateItem',
          <DBusValue>[
            DBusDict.stringVariant(<String, DBusValue>{
              '$_ifItem.Label': DBusString(secretItemLabel),
              '$_ifItem.Attributes': _attributes(remoteId),
            }),
            DBusStruct(<DBusValue>[
              session,
              DBusArray.byte(<int>[]),
              DBusArray.byte(utf8.encode(password)),
              DBusString('text/plain'),
            ]),
            DBusBoolean(true),
          ],
        );
        // A prompt here means the keyring locked again between two calls.
        if (r.returnValues[1].asObjectPath().value != '/') {
          throw const _Locked();
        }
      });

  @override
  Future<void> deletePassword(String remoteId) => _op((c, col, session) async {
    final List<DBusObjectPath> hits = await _search(c, col, remoteId);
    for (final DBusObjectPath item in hits) {
      await _call(c, item, _ifItem, 'Delete', const <DBusValue>[]);
    }
  });

  // ---- internals ----

  DBusDict _attributes(String remoteId) =>
      DBusDict(DBusSignature('s'), DBusSignature('s'), <DBusValue, DBusValue>{
        DBusString('xdg:schema'): DBusString(secretSchema),
        DBusString('remote-id'): DBusString(remoteId),
      });

  Future<List<DBusObjectPath>> _search(
    DBusClient c,
    DBusObjectPath col,
    String remoteId,
  ) async {
    final DBusMethodSuccessResponse r = await _call(
      c,
      col,
      _ifCollection,
      'SearchItems',
      <DBusValue>[_attributes(remoteId)],
    );
    return r.returnValues[0].asObjectPathArray().toList();
  }

  Future<DBusMethodSuccessResponse> _call(
    DBusClient c,
    DBusObjectPath path,
    String interface,
    String name,
    List<DBusValue> values,
  ) => c
      .callMethod(
        destination: secretServiceName,
        path: path,
        interface: interface,
        name: name,
        values: values,
      )
      .timeout(callTimeout);

  DBusClient? _tryConnect() {
    try {
      return _connect();
    } catch (_) {
      return null;
    }
  }

  Future<void> _close(DBusClient c) async {
    try {
      await c.close();
    } catch (_) {
      // Nothing left to clean up.
    }
  }

  /// Runs [body] with a probed collection and an open session. Maps the state
  /// to the exceptions of SS8 and everything else to [SecretStoreFailure].
  Future<T> _op<T>(
    Future<T> Function(DBusClient, DBusObjectPath, DBusObjectPath) body,
  ) => _runner.run(() async {
    final DBusClient? client = _tryConnect();
    if (client == null) {
      _remember(SecretServiceState.missing);
      throw const SecretStoreUnavailable();
    }
    DBusObjectPath? session;
    try {
      final _Probe probe = await _probe(client, allowPrompt: true);
      _remember(probe.state);
      switch (probe.state) {
        case SecretServiceState.missing:
          throw const SecretStoreUnavailable();
        case SecretServiceState.locked:
          throw const SecretStoreLocked();
        case SecretServiceState.available:
          break;
      }
      session = await _openSession(client);
      return await body(client, probe.collection!, session);
    } on SecretStoreException {
      rethrow;
    } on _Locked {
      _cached = SecretServiceState.locked;
      throw const SecretStoreLocked();
    } on _NoService {
      _cached = SecretServiceState.missing;
      throw const SecretStoreUnavailable();
    } on TimeoutException {
      // No reply within the limit (SS4.4).
      _cached = SecretServiceState.missing;
      throw const SecretStoreUnavailable();
    } catch (e) {
      // The bus or the service misbehaved. Do not trust the cached state.
      _cached = null;
      throw SecretStoreFailure(cause: e.runtimeType);
    } finally {
      if (session != null) {
        try {
          await _call(
            client,
            session,
            _ifSession,
            'Close',
            const <DBusValue>[],
          );
        } catch (_) {
          // The service drops the session when the client disconnects.
        }
      }
      await _close(client);
    }
  });

  Future<DBusObjectPath> _openSession(DBusClient c) async {
    final DBusMethodSuccessResponse r = await _call(
      c,
      DBusObjectPath(_rootPath),
      _ifService,
      'OpenSession',
      <DBusValue>[DBusString('plain'), DBusVariant(DBusString(''))],
    );
    return r.returnValues[1].asObjectPath();
  }

  /// Finds the default collection and its lock state, and unlocks when allowed.
  Future<_Probe> _probe(DBusClient c, {required bool allowPrompt}) async {
    final DBusObjectPath root = DBusObjectPath(_rootPath);
    final DBusObjectPath collection;
    try {
      final DBusMethodSuccessResponse alias = await _call(
        c,
        root,
        _ifService,
        'ReadAlias',
        <DBusValue>[DBusString('default')],
      );
      collection = alias.returnValues[0].asObjectPath();
    } on DBusServiceUnknownException {
      return _Probe(SecretServiceState.missing);
    } on DBusErrorException catch (e) {
      // Activation failed or the name has no owner.
      if (e.errorName == 'org.freedesktop.DBus.Error.NameHasNoOwner' ||
          e.errorName == 'org.freedesktop.DBus.Error.ServiceUnknown' ||
          e.errorName == 'org.freedesktop.DBus.Error.Spawn.ChildExited' ||
          e.errorName == 'org.freedesktop.DBus.Error.NoReply') {
        return _Probe(SecretServiceState.missing);
      }
      rethrow;
    } on TimeoutException {
      return _Probe(SecretServiceState.missing);
    } on Exception {
      // No session bus, a refused connection or a closed socket: first contact
      // failed, so there is no service to talk to.
      return _Probe(SecretServiceState.missing);
    }
    if (collection.value == '/') return _Probe(SecretServiceState.missing);

    if (!await _isLocked(c, collection)) {
      return _Probe(SecretServiceState.available, collection);
    }
    if (allowPrompt && !_promptUsed) {
      _promptUsed = true;
      await _unlock(c, collection);
      if (!await _isLocked(c, collection)) {
        return _Probe(SecretServiceState.available, collection);
      }
    }
    return _Probe(SecretServiceState.locked, collection);
  }

  Future<bool> _isLocked(DBusClient c, DBusObjectPath collection) async {
    final DBusValue v = await DBusRemoteObject(
      c,
      name: secretServiceName,
      path: collection,
    ).getProperty(_ifCollection, 'Locked').timeout(callTimeout);
    return v.asBoolean();
  }

  /// Asks the service to unlock. Waits at most [promptTimeout] for the user.
  /// Failure to unlock is not an error here: the caller reads `Locked` again.
  Future<void> _unlock(DBusClient c, DBusObjectPath collection) async {
    final DBusMethodSuccessResponse r = await _call(
      c,
      DBusObjectPath(_rootPath),
      _ifService,
      'Unlock',
      <DBusValue>[
        DBusArray.objectPath(<DBusObjectPath>[collection]),
      ],
    );
    final DBusObjectPath prompt = r.returnValues[1].asObjectPath();
    if (prompt.value == '/') return;
    final DBusRemoteObject obj = DBusRemoteObject(
      c,
      name: secretServiceName,
      path: prompt,
    );
    // Listen before calling Prompt so the signal cannot be missed.
    final Future<DBusSignal> completed = DBusRemoteObjectSignalStream(
      object: obj,
      interface: _ifPrompt,
      name: 'Completed',
    ).first;
    try {
      await _call(c, prompt, _ifPrompt, 'Prompt', <DBusValue>[DBusString('')]);
      await completed.timeout(promptTimeout);
    } on TimeoutException {
      try {
        await _call(c, prompt, _ifPrompt, 'Dismiss', const <DBusValue>[]);
      } catch (_) {
        // The prompt may be gone already.
      }
    }
  }
}
