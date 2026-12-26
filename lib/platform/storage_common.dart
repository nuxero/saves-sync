/// Types shared by the storage interfaces.
library;

import 'dart:async';

import 'package:meta/meta.dart';

import 'storage_exception.dart';

enum EntryType { file, directory }

/// A path relative to a remote's base path or to a folder root.
///
/// Holds segments, never a joined string, so no URL encoding, separators or
/// Android document IDs leak into the contract. Segments that could escape the
/// root (`..`, `/`) are rejected, so a hostile server listing cannot make one.
@immutable
final class RelPath {
  final List<String> segments;

  RelPath(Iterable<String> segments)
    : segments = List<String>.unmodifiable(segments) {
    for (final String s in this.segments) {
      _checkSegment(s);
    }
  }

  static final RelPath root = RelPath(const <String>[]);

  static void _checkSegment(String s) {
    if (s.isEmpty ||
        s == '.' ||
        s == '..' ||
        s.contains('/') ||
        s.contains('\\') ||
        s.contains('\u0000')) {
      throw ArgumentError.value(s, 'segment', 'invalid path segment');
    }
  }

  bool get isRoot => segments.isEmpty;

  /// The last segment. Throws on the root.
  String get name => segments.last;

  RelPath child(String name) => RelPath(<String>[...segments, name]);

  /// Null for the root.
  RelPath? get parent =>
      isRoot ? null : RelPath(segments.sublist(0, segments.length - 1));

  @override
  bool operator ==(Object other) =>
      other is RelPath &&
      other.segments.length == segments.length &&
      Iterable<int>.generate(segments.length)
          .every((int i) => segments[i] == other.segments[i]);

  @override
  int get hashCode => Object.hashAll(segments);

  @override
  String toString() => segments.join('/');
}

/// Cooperative cancellation for transfers and listings (R4.8, R5.12).
class CancelToken {
  final Completer<void> _completer = Completer<void>();

  bool get isCancelled => _completer.isCompleted;
  Future<void> get whenCancelled => _completer.future;

  void cancel() {
    if (!_completer.isCompleted) _completer.complete();
  }

  /// Throws [StorageCancelled] when cancelled.
  void throwIfCancelled() {
    if (isCancelled) throw const StorageCancelled();
  }
}

/// Called with the total number of bytes transferred so far.
typedef ProgressCallback = void Function(int bytesDone);
