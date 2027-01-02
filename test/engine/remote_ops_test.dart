import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/domain/operation_log.dart';
import 'package:save_sync/engine/remote_ops.dart';
import 'package:save_sync/platform/remote_storage.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

import 'package:save_sync/data/in_memory_operation_log.dart';

import '../fakes/fake_remote_storage.dart';
import '../fakes/faulty_remote_storage.dart';
import 'test_support.dart';

RelPath p(String s) => RelPath(s.split('/'));
StorageNetworkError net() => const StorageNetworkError('net');

void main() {
  late FakeRemoteStorage fake;
  late FaultyRemoteStorage s;
  late FakeWait wait;
  late RetryContext ctx;

  setUp(() {
    fake = FakeRemoteStorage();
    s = FaultyRemoteStorage(fake);
    wait = FakeWait();
    ctx = RetryContext(wait: wait.call);
  });

  group('createFolderOnce', () {
    test('creates the folder', () async {
      await createFolderOnce(s, p('a'), tolerateExists: false, retry: ctx);
      expect(fake.tree.isDir(p('a')), isTrue);
    });

    test('exists on the first attempt: thrown unless tolerated', () async {
      fake.tree.createFolder(p('a'));
      await expectLater(
        createFolderOnce(s, p('a'), tolerateExists: false, retry: ctx),
        throwsA(isA<StorageAlreadyExists>()),
      );
      await createFolderOnce(s, p('a'), tolerateExists: true, retry: ctx);
    });

    test('a lost reply: the repeat finds it and counts as success', () async {
      // First attempt: the folder is made, then the reply is lost.
      int n = 0;
      final _LostReply lost = _LostReply(fake, (RemoteStorage i) async {
        await i.createFolder(p('a'));
        if (n++ == 0) throw net();
      });
      await createFolderOnce(lost, p('a'), tolerateExists: false, retry: ctx);
      expect(fake.tree.isDir(p('a')), isTrue);
      expect(wait.delays, hasLength(1));
    });

    test('network errors to the end are thrown', () async {
      s.failOn(RemoteMethod.createFolder, error: net);
      await expectLater(
        createFolderOnce(s, p('a'), tolerateExists: true, retry: ctx),
        throwsA(isA<StorageNetworkError>()),
      );
      expect(s.callsOf(RemoteMethod.createFolder), hasLength(4));
    });

    test('a missing parent is thrown, not retried', () async {
      await expectLater(
        createFolderOnce(s, p('x/y'), tolerateExists: true, retry: ctx),
        throwsA(isA<StorageNotFound>()),
      );
      expect(s.callsOf(RemoteMethod.createFolder), hasLength(1));
    });
  });

  group('renameChecked', () {
    setUp(() {
      fake.tree.createFolder(p('from'));
      fake.tree.putFile(p('from/f'), Uint8List(3));
    });

    test('renames', () async {
      await renameChecked(s, p('from'), p('to'), retry: ctx);
      expect(fake.tree.exists(p('to/f')), isTrue);
      expect(fake.tree.exists(p('from')), isFalse);
    });

    test('target exists: StorageAlreadyExists, nothing changes', () async {
      fake.tree.createFolder(p('to'));
      await expectLater(
        renameChecked(s, p('from'), p('to'), retry: ctx),
        throwsA(isA<StorageAlreadyExists>()),
      );
      expect(fake.tree.exists(p('from/f')), isTrue);
    });

    test('a lost reply: the repeat says not found, stat says done', () async {
      int n = 0;
      final _LostReply lost = _LostReply(fake, (RemoteStorage i) async {
        await i.rename(p('from'), p('to'));
        if (n++ == 0) throw net();
      });
      await renameChecked(lost, p('from'), p('to'), retry: ctx);
      expect(fake.tree.exists(p('to/f')), isTrue);
    });

    test('network errors to the end but the rename worked: done', () async {
      final _LostReply lost = _LostReply(fake, (RemoteStorage i) async {
        if (!fake.tree.exists(p('to'))) await i.rename(p('from'), p('to'));
        throw net();
      }, statsWork: true);
      await renameChecked(lost, p('from'), p('to'), retry: ctx);
    });

    test('network errors to the end and nothing renamed: thrown', () async {
      s.failOn(RemoteMethod.rename, error: net);
      await expectLater(
        renameChecked(s, p('from'), p('to'), retry: ctx),
        throwsA(isA<StorageNetworkError>()),
      );
      expect(fake.tree.exists(p('from')), isTrue);
    });

    test('a real not found on the first attempt is thrown at once', () async {
      await expectLater(
        renameChecked(s, p('nope'), p('to'), retry: ctx),
        throwsA(isA<StorageNotFound>()),
      );
      expect(s.callsOf(RemoteMethod.stat), isEmpty);
    });

    test('not found on a repeat, but the target is missing: thrown', () async {
      s.failOn(RemoteMethod.rename, error: net, first: 1);
      fake.tree.delete(p('from'));
      await expectLater(
        renameChecked(s, p('from'), p('to'), retry: ctx),
        throwsA(isA<StorageNotFound>()),
      );
    });

    test('passes no cancel token', () async {
      final Gate g = s.hold(RemoteMethod.rename);
      final Future<void> f = renameChecked(s, p('from'), p('to'), retry: ctx);
      await g.waitForArrivals(1);
      expect(g.tokens.single, isNull);
      g.open();
      await f;
    });
  });

  group('deleteTree', () {
    test('deletes a folder with content', () async {
      fake.tree.createFolder(p('a'));
      fake.tree.putFile(p('a/f'), Uint8List(1));
      await deleteTree(s, p('a'), retry: ctx);
      expect(fake.tree.exists(p('a')), isFalse);
    });

    test('not found counts as done', () async {
      await deleteTree(s, p('gone'), retry: ctx);
    });

    test('a lost reply: the repeat says not found, counts as done', () async {
      fake.tree.createFolder(p('a'));
      int n = 0;
      final _LostReply lost = _LostReply(fake, (RemoteStorage i) async {
        await i.delete(p('a'));
        if (n++ == 0) throw net();
      });
      await deleteTree(lost, p('a'), retry: ctx);
    });

    test('network errors to the end are thrown', () async {
      fake.tree.createFolder(p('a'));
      s.failOn(RemoteMethod.delete, error: net);
      await expectLater(
        deleteTree(s, p('a'), retry: ctx),
        throwsA(isA<StorageNetworkError>()),
      );
    });
  });

  test('a repeat is logged by withRetry with the operation name', () async {
    final InMemoryOperationLog log = InMemoryOperationLog();
    s.failOn(RemoteMethod.createFolder, error: net, first: 1);
    await createFolderOnce(
      s,
      p('a'),
      tolerateExists: true,
      retry: RetryContext(wait: wait.call, log: log),
    );
    final List<LogEntry> entries = await log.read();
    expect(entries.single.fields['op'], 'push.createFolder');
    expect(entries.single.level, LogLevel.warning);
  });
}

/// A storage whose `createFolder`, `rename` and `delete` run [action] on the
/// real storage, then may throw (a reply that was lost).
class _LostReply implements RemoteStorage {
  _LostReply(this.inner, this.action, {this.statsWork = false});
  final FakeRemoteStorage inner;
  final Future<void> Function(RemoteStorage) action;
  final bool statsWork;

  @override
  Future<void> createFolder(RelPath path, {CancelToken? cancel}) =>
      action(inner);
  @override
  Future<void> rename(RelPath from, RelPath to, {CancelToken? cancel}) =>
      action(inner);
  @override
  Future<void> delete(RelPath path, {CancelToken? cancel}) => action(inner);
  @override
  Future<RemoteEntry?> stat(RelPath path, {CancelToken? cancel}) =>
      inner.stat(path);
  @override
  Future<List<RemoteEntry>> list(RelPath path, {CancelToken? cancel}) =>
      inner.list(path);
  @override
  Future<void> upload(
    RelPath path,
    Stream<List<int>> data, {
    required int length,
    ProgressCallback? onProgress,
    CancelToken? cancel,
  }) => inner.upload(path, data, length: length);
  @override
  Stream<List<int>> download(
    RelPath path, {
    ProgressCallback? onProgress,
    CancelToken? cancel,
  }) => inner.download(path);
}
