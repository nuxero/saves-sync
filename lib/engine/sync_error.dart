/// Typed errors of the sync engine (spec `snapshot-listing`, SL7, design 9).
/// `push` and `pull` reuse this type.
library;

import 'package:meta/meta.dart';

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

  /// The runtime type of the exception that caused this, for the log only.
  final String? errorType;

  const SyncError(
    this.kind,
    this.message, {
    this.accessLost,
    this.trust,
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
      other.errorType == errorType;

  @override
  int get hashCode => Object.hash(kind, message, accessLost, errorType);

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
