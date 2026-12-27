/// `secrets.index`: the IDs whose password was written to the keyring and not
/// deleted since (spec secret-store, design 6.3).
///
/// It also lists deletes that could not reach the keyring yet. It lets
/// `LinuxSecretStore` tell "no password" from "password in a keyring
/// I cannot reach now". It holds IDs, never passwords. A missing or damaged
/// file reads as empty.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../platform/secret_exception.dart';
import 'secure_files.dart';

const String indexFileName = 'secrets.index';

class SecretIndex {
  SecretIndex(this._files);
  final SecureFiles _files;

  /// IDs written to the keyring and not deleted since.
  Future<Set<String>> read() async => (await _load()).ids;

  /// IDs deleted while the keyring could not be reached. Their keyring items
  /// are removed at the next check that finds the keyring usable.
  Future<Set<String>> readPendingDeletes() async => (await _load()).pending;

  /// The ID is in the keyring now. A pending delete for it is void.
  Future<void> add(String id) =>
      _update((Set<String> ids, Set<String> pending) {
        final bool a = ids.add(id);
        final bool b = pending.remove(id);
        return a || b;
      });

  /// The ID is gone from the keyring.
  Future<void> remove(String id) =>
      _update((Set<String> ids, Set<String> pending) {
        final bool a = ids.remove(id);
        final bool b = pending.remove(id);
        return a || b;
      });

  /// The ID was deleted, but the keyring item could not be removed now.
  Future<void> markPendingDelete(String id) =>
      _update((Set<String> ids, Set<String> pending) {
        final bool a = ids.remove(id);
        final bool b = pending.add(id);
        return a || b;
      });

  Future<({Set<String> ids, Set<String> pending})> _load() async {
    final File f = _files.file(indexFileName);
    final String text;
    try {
      if (!f.existsSync()) return (ids: <String>{}, pending: <String>{});
      await _files.tighten(f);
      text = await f.readAsString();
    } on FileSystemException catch (e) {
      // A file we cannot read is not an empty one: an empty answer could hide
      // a pending delete and lose it at the next write.
      throw SecretStoreFailure(cause: e.runtimeType);
    }
    try {
      final Map<String, Object?> json =
          jsonDecode(text) as Map<String, Object?>;
      Set<String> list(String key) =>
          ((json[key] ?? <Object?>[]) as List<Object?>).cast<String>().toSet();
      return (ids: list('ids'), pending: list('pendingDelete'));
    } on Object {
      // Damaged content (only possible by outside editing, writes are atomic):
      // the documented fallback is an empty index (design 6.3).
      return (ids: <String>{}, pending: <String>{});
    }
  }

  Future<void> _update(
    bool Function(Set<String> ids, Set<String> pending) change,
  ) => _files.locked(() => _updateLocked(change));

  Future<void> _updateLocked(
    bool Function(Set<String> ids, Set<String> pending) change,
  ) async {
    final ({Set<String> ids, Set<String> pending}) cur = await _load();
    if (!change(cur.ids, cur.pending)) return;
    if (cur.ids.isEmpty && cur.pending.isEmpty) {
      final File f = _files.file(indexFileName);
      try {
        if (f.existsSync()) await f.delete();
      } on FileSystemException catch (e) {
        throw SecretStoreFailure(cause: e.runtimeType);
      }
      return;
    }
    List<String> sorted(Set<String> s) => s.toList()..sort();
    await _files.writeAtomic(
      indexFileName,
      Uint8List.fromList(
        utf8.encode(
          jsonEncode(<String, Object?>{
            'v': 1,
            'ids': sorted(cur.ids),
            'pendingDelete': sorted(cur.pending),
          }),
        ),
      ),
    );
  }
}
