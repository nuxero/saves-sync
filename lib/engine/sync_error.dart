/// Typed errors of the sync engine (spec `snapshot-listing`, SL7, design 9).
/// `push` and `pull` reuse this type.
library;

import 'package:meta/meta.dart';

import '../domain/rules/folder_overlap.dart';
import '../platform/storage_exception.dart';

enum SyncErrorKind {
  network,
  wrongCredentials,
  forbidden,
  passwordUnavailable,
  trustRequired,
  accessLost,
  basePathMissing,
  notFound,
  gameMissing,
  remoteMissing,
  invalidGameFolderName,
  invalidRemote,
  tooLarge,
  operationBusy,
  foldersOverlap,
  deviceNameMissing,
  snapshotExists,
  verifyFailed,
  sourceChanged,
  other,
}

/// An error the UI can show. [message] is plain language and names the
/// action. It never holds a password, header, URL or folder locator (SL7.3).
@immutable
final class SyncError {
  final SyncErrorKind kind;
  final String message;

  /// For [SyncErrorKind.accessLost].
  final AccessLostReason? accessLost;

  /// For [SyncErrorKind.trustRequired]: the certificate or `http://` problem.
  final StorageTrustRequired? trust;

  /// For [SyncErrorKind.foldersOverlap]: how the two folders relate.
  final FolderRelation? overlap;

  /// The runtime type of the exception that caused this, for the log only.
  final String? errorType;

  const SyncError(
    this.kind,
    this.message, {
    this.accessLost,
    this.trust,
    this.overlap,
    this.errorType,
  });

  static const SyncError basePathMissing = SyncError(
    SyncErrorKind.basePathMissing,
    'The base path of this remote was not found. '
    'Open the remote and check the base path.',
  );

  static const SyncError gameMissing = SyncError(
    SyncErrorKind.gameMissing,
    'This game no longer exists. Go back to the game list.',
  );

  static const SyncError remoteMissing = SyncError(
    SyncErrorKind.remoteMissing,
    'The remote of this game was deleted. Edit the game and choose a remote.',
  );

  static const SyncError invalidGameFolderName = SyncError(
    SyncErrorKind.invalidGameFolderName,
    'The label of this game has no letter a-z or digit, so it has no folder '
    'on the remote. Edit the game and change its label.',
  );

  static const SyncError tooLarge = SyncError(
    SyncErrorKind.tooLarge,
    'This snapshot has more than 100,000 files or 64 folder levels, '
    'which the app cannot handle.',
  );

  // Spec `push` (design 9).

  static const SyncError operationBusy = SyncError(
    SyncErrorKind.operationBusy,
    'Another operation is running for this game. Wait until it ends.',
  );

  static const SyncError deviceNameMissing = SyncError(
    SyncErrorKind.deviceNameMissing,
    'This device has no name yet. Set a device name in the settings.',
  );

  static const SyncError snapshotExists = SyncError(
    SyncErrorKind.snapshotExists,
    'A snapshot with this name exists already. Wait a second and push again.',
  );

  static const SyncError sourceChanged = SyncError(
    SyncErrorKind.sourceChanged,
    'A file in the target folder changed during the push. Close the game or '
    'the tool that writes it, and push again.',
  );

  static const SyncError targetTooLarge = SyncError(
    SyncErrorKind.tooLarge,
    'The target folder has more than 100,000 files or 64 folder levels, '
    'which the app cannot push.',
  );

  static const SyncError sizeUnknown = SyncError(
    SyncErrorKind.other,
    'The app cannot read the size of a file in the target folder. '
    'Pick the folder again.',
  );

  static const SyncError journalUnavailable = SyncError(
    SyncErrorKind.other,
    'The app cannot write its own data folder. Free some space on this '
    'device and try again.',
  );

  /// [count] is the number of files that are missing, different or extra.
  factory SyncError.verifyFailed(int count) => SyncError(
    SyncErrorKind.verifyFailed,
    'The remote does not hold what was sent ($count '
    '${count == 1 ? 'file' : 'files'} missing, different or extra). Nothing '
    'was saved. Try again; if it repeats, check the free space and the '
    'server.',
  );

  /// R3.10: names the folders by what the user called them, never by locator.
  factory SyncError.foldersOverlap(
    FolderRelation relation, {
    required String gameLabel,
    required String remoteName,
  }) => SyncError(SyncErrorKind.foldersOverlap, switch (relation) {
    FolderRelation.same =>
      'The target folder of "$gameLabel" is the same folder as the storage '
          'folder remote "$remoteName". Pick different folders.',
    FolderRelation.aInsideB =>
      'The target folder of "$gameLabel" is inside the storage folder '
          'remote "$remoteName". Pick different folders.',
    FolderRelation.bInsideA =>
      'The storage folder remote "$remoteName" is inside the target '
          'folder of "$gameLabel". Pick different folders.',
    _ =>
      'The app cannot tell if the target folder of "$gameLabel" and the '
          'storage folder remote "$remoteName" are separate. Pick folders '
          'on different drives, or pick them again.',
  }, overlap: relation);

  static const String otherMessage =
      'Something went wrong while reading the remote. Try again.';

  /// An exception thrown by `RemoteOpener.open`.
  factory SyncError.invalidRemote(Object error) => SyncError(
    SyncErrorKind.invalidRemote,
    error is StorageException
        ? error.message
        : 'The server address of this remote is not valid. '
              'Open the remote and check it.',
    errorType: error.runtimeType.toString(),
  );

  @override
  bool operator ==(Object other) =>
      other is SyncError &&
      other.kind == kind &&
      other.message == message &&
      other.accessLost == accessLost &&
      other.overlap == overlap &&
      other.errorType == errorType;

  @override
  int get hashCode =>
      Object.hash(kind, message, accessLost, overlap, errorType);

  @override
  String toString() => 'SyncError(${kind.name}: $message)';
}

/// Maps a thrown object to a [SyncError] (design 9). [StorageCancelled] is
/// not an error for the caller; it maps to `other` only as a last resort.
SyncError syncErrorOf(Object error) {
  final String type = error.runtimeType.toString();
  return switch (error) {
    StorageNetworkError e => SyncError(
      SyncErrorKind.network,
      e.message,
      errorType: type,
    ),
    StorageAuthFailed e => SyncError(
      switch (e.reason) {
        AuthFailedReason.credentials => SyncErrorKind.wrongCredentials,
        AuthFailedReason.forbidden => SyncErrorKind.forbidden,
        AuthFailedReason.passwordUnavailable =>
          SyncErrorKind.passwordUnavailable,
      },
      e.message,
      errorType: type,
    ),
    StorageTrustRequired e => SyncError(
      SyncErrorKind.trustRequired,
      e.message,
      trust: e,
      errorType: type,
    ),
    StorageAccessLost e => SyncError(
      SyncErrorKind.accessLost,
      e.message,
      accessLost: e.reason,
      errorType: type,
    ),
    StorageNotFound e => SyncError(
      SyncErrorKind.notFound,
      e.message,
      errorType: type,
    ),
    StorageAlreadyExists e => SyncError(
      SyncErrorKind.other,
      e.message,
      errorType: type,
    ),
    StorageOtherError e => SyncError(
      SyncErrorKind.other,
      e.message,
      errorType: type,
    ),
    StorageCancelled _ => SyncError(
      SyncErrorKind.other,
      SyncError.otherMessage,
      errorType: type,
    ),
    _ => SyncError(
      SyncErrorKind.other,
      SyncError.otherMessage,
      errorType: type,
    ),
  };
}
