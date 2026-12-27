/// Folder chooser contract.
///
/// Implemented in spec `folder-access` (`LinuxFolderPicker`,
/// `AndroidFolderPicker`). The UI calls this when the user adds a storage
/// folder remote or sets a target folder (R2.4, R3.6), and again when access is
/// lost (R3.7).
library;

import 'folder_access.dart';

abstract interface class FolderPicker {
  /// Opens the system folder chooser. Returns null when the user cancels.
  /// [initial] is a hint for where to start. The picked folder is never
  /// written to.
  ///
  /// On Android the returned folder has a persisted read and write grant.
  /// Throws a StorageException when the chooser fails or the app cannot keep
  /// access to the folder.
  Future<FolderRef?> pickFolder({FolderRef? initial});

  /// True when the user can type a path (Linux). False on Android.
  bool get supportsTypedPath;

  /// Turns typed text into a [FolderRef] and checks that it is a readable
  /// folder. Throws StorageNotFound or StorageAccessLost with a message that
  /// says what to do. Throws UnsupportedError when [supportsTypedPath] is
  /// false.
  Future<FolderRef> fromTypedPath(String text);

  /// Drops the persisted grant for [ref]. Call it when no game or remote uses
  /// the folder any more: Android allows only 128 grants (512 from Android 11).
  /// Does nothing on Linux or when the grant is not held.
  Future<void> release(FolderRef ref);
}
