import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/adapters/android_folder_access.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

import 'fake_tree.dart';

/// Plays the Kotlin side of the channel in memory, with the same protocol and
/// error codes (design 5.2). Lets the Dart client run on a Linux machine.
class FakeSafChannel {
  FakeSafChannel() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, _handle);
  }

  final MethodChannel channel = const MethodChannel(safChannelName);
  final Map<String, FakeTree> trees = <String, FakeTree>{};
  final Set<String> lost = <String>{};
  final Map<int, _Read> _reads = <int, _Read>{};
  final Map<int, _Write> _writes = <int, _Write>{};
  int _next = 1;
  final List<String> log = <String>[];
  int chunkSize = 256 * 1024;
  Object? Function(String method)? injectError;

  int get openHandles => _reads.length + _writes.length;

  void dispose() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  }

  RelPath _p(Object? segs) => RelPath((segs! as List<Object?>).cast<String>());

  Future<Object?> _handle(MethodCall c) async {
    log.add(c.method);
    final Map<Object?, Object?> a =
        (c.arguments as Map<Object?, Object?>?) ?? const {};
    final Object? inj = injectError?.call(c.method);
    if (inj != null) throw inj;
    final String? root = a['root'] as String?;
    if (root != null && lost.contains(root)) {
      throw PlatformException(
        code: 'access_lost_permission',
        message: 'Save Sync lost access to this folder. Pick the folder again.',
      );
    }
    final FakeTree? t = root == null
        ? null
        : trees.putIfAbsent(root, FakeTree.new);
    try {
      switch (c.method) {
        case 'list':
          return <Object?>[
            for (final (String n, bool d, int? s) in t!.list(_p(a['segments'])))
              <String, Object?>{'name': n, 'dir': d, 'size': s},
          ];
        case 'stat':
          final RelPath p = _p(a['segments']);
          if (!t!.exists(p)) return null;
          return <String, Object?>{'dir': t.isDir(p), 'size': t.size(p)};
        case 'openRead':
          final Uint8List bytes = t!.read(_p(a['segments']));
          final int h = _next++;
          _reads[h] = _Read(bytes);
          return h;
        case 'read':
          final _Read r = _reads[a['handle']]!;
          if (r.pos >= r.bytes.length) return null;
          final int end = (r.pos + chunkSize).clamp(0, r.bytes.length);
          final Uint8List out = Uint8List.sublistView(r.bytes, r.pos, end);
          r.pos = end;
          return out;
        case 'closeRead':
          _reads.remove(a['handle']);
          return null;
        case 'openWrite':
          final RelPath p = _p(a['segments']);
          t!.checkWritable(p);
          if (a['overwrite'] != true && t.exists(p)) {
            throw const StorageAlreadyExists('exists');
          }
          final int h = _next++;
          _writes[h] = _Write(t, p);
          return h;
        case 'write':
          _writes[a['handle']]!.buf.add(a['bytes']! as Uint8List);
          return null;
        case 'closeWrite':
          final _Write w = _writes.remove(a['handle'])!;
          if (a['commit'] == true) w.tree.putFile(w.path, w.buf.takeBytes());
          return null;
        case 'createFolder':
          t!.createFolder(_p(a['segments']));
          return null;
        case 'rename':
          t!.rename(_p(a['from']), _p(a['to']));
          return null;
        case 'delete':
          t!.delete(_p(a['segments']));
          return null;
        case 'freeSpace':
          return null;
      }
    } on StorageNotFound catch (e) {
      throw PlatformException(code: 'not_found', message: e.message);
    } on StorageAlreadyExists catch (e) {
      throw PlatformException(code: 'already_exists', message: e.message);
    } on StorageException catch (e) {
      throw PlatformException(code: 'other', message: e.message);
    }
    throw MissingPluginException(c.method);
  }
}

class _Read {
  _Read(this.bytes);
  final Uint8List bytes;
  int pos = 0;
}

class _Write {
  _Write(this.tree, this.path);
  final FakeTree tree;
  final RelPath path;
  final BytesBuilder buf = BytesBuilder();
}
