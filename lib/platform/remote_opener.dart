/// Turns a saved [Remote] into a [RemoteStorage] (spec `snapshot-listing`,
/// SL2 and design 4.1). Implemented in `adapters`; used by the sync engine.
library;

import '../domain/models/remote.dart';
import 'remote_storage.dart';

/// A [RemoteStorage] and the way to release what it holds.
abstract interface class RemoteHandle {
  RemoteStorage get storage;

  /// Releases the storage's resources (the WebDAV connection pool). Safe to
  /// call more than once.
  void close();
}

abstract interface class RemoteOpener {
  /// Sends no request and reads no password (SL2.3). Throws
  /// `StorageException` when the saved remote cannot be used, for example an
  /// address that no longer parses.
  RemoteHandle open(Remote remote);
}
