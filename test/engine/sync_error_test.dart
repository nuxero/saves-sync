import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/domain/models/certificate.dart';
import 'package:save_sync/engine/sync_error.dart';
import 'package:save_sync/platform/storage_exception.dart';

void main() {
  final List<(String, Object, SyncErrorKind, String)> rows =
      <(String, Object, SyncErrorKind, String)>[
        (
          'network',
          const StorageNetworkError('No connection. Check the network.'),
          SyncErrorKind.network,
          'No connection. Check the network.',
        ),
        (
          'credentials',
          const StorageAuthFailed(
            'Wrong user name or password.',
            reason: AuthFailedReason.credentials,
          ),
          SyncErrorKind.wrongCredentials,
          'Wrong user name or password.',
        ),
        (
          'forbidden',
          const StorageAuthFailed(
            'Not allowed.',
            reason: AuthFailedReason.forbidden,
          ),
          SyncErrorKind.forbidden,
          'Not allowed.',
        ),
        (
          'password unavailable',
          const StorageAuthFailed(
            'No password saved.',
            reason: AuthFailedReason.passwordUnavailable,
          ),
          SyncErrorKind.passwordUnavailable,
          'No password saved.',
        ),
        (
          'trust required',
          const StorageTrustRequired(
            'Confirm http.',
            problem: TrustProblem.plainHttpNotConfirmed,
          ),
          SyncErrorKind.trustRequired,
          'Confirm http.',
        ),
        (
          'not found',
          const StorageNotFound('Gone.'),
          SyncErrorKind.notFound,
          'Gone.',
        ),
        (
          'already exists',
          const StorageAlreadyExists('Exists.'),
          SyncErrorKind.other,
          'Exists.',
        ),
        (
          'other storage error',
          const StorageOtherError('This is a file, not a folder.'),
          SyncErrorKind.other,
          'This is a file, not a folder.',
        ),
        (
          'cancelled (last resort)',
          const StorageCancelled(),
          SyncErrorKind.other,
          SyncError.otherMessage,
        ),
        (
          'not a StorageException',
          StateError('secret detail p4ssw0rd'),
          SyncErrorKind.other,
          SyncError.otherMessage,
        ),
      ];

  for (final (String name, Object error, SyncErrorKind kind, String msg)
      in rows) {
    test('maps $name', () {
      final SyncError e = syncErrorOf(error);
      expect(e.kind, kind);
      expect(e.message, msg);
      expect(e.errorType, error.runtimeType.toString());
    });
  }

  for (final AccessLostReason r in AccessLostReason.values) {
    test('access lost keeps the reason ${r.name}', () {
      final SyncError e = syncErrorOf(StorageAccessLost('Pick it.', reason: r));
      expect(e.kind, SyncErrorKind.accessLost);
      expect(e.accessLost, r);
      expect(e.message, 'Pick it.');
    });
  }

  test('trust required carries the exception', () {
    final StorageTrustRequired t = StorageTrustRequired(
      'Check the certificate.',
      problem: TrustProblem.certificateUntrusted,
      presented: CertificateInfo(
        sha256: 'ab' * 32,
        subject: 'CN=host',
        issuer: 'CN=ca',
        notBefore: DateTime.utc(2024),
        notAfter: DateTime.utc(2030),
      ),
    );
    final SyncError e = syncErrorOf(t);
    expect(e.trust, same(t));
    expect(e.message, isNot(contains('CN=host')));
  });

  test('an unexpected exception message never reaches the error', () {
    final SyncError e = syncErrorOf(StateError('p4ssw0rd https://u:p@h/'));
    expect(e.message, isNot(contains('p4ssw0rd')));
    expect(e.toString(), isNot(contains('p4ssw0rd')));
  });

  test('fixed errors have their text and kind', () {
    expect(SyncError.basePathMissing.kind, SyncErrorKind.basePathMissing);
    expect(SyncError.gameMissing.kind, SyncErrorKind.gameMissing);
    expect(SyncError.remoteMissing.kind, SyncErrorKind.remoteMissing);
    expect(
      SyncError.invalidGameFolderName.kind,
      SyncErrorKind.invalidGameFolderName,
    );
    expect(SyncError.tooLarge.kind, SyncErrorKind.tooLarge);
    expect(SyncError.tooLarge.message, contains('100,000'));
    for (final SyncError e in <SyncError>[
      SyncError.basePathMissing,
      SyncError.gameMissing,
      SyncError.remoteMissing,
      SyncError.invalidGameFolderName,
      SyncError.tooLarge,
    ]) {
      expect(e.message, isNotEmpty);
    }
  });

  test('invalidRemote uses the exception message', () {
    final SyncError e = SyncError.invalidRemote(
      const StorageOtherError(
        'The server address of this remote is not valid.',
      ),
    );
    expect(e.kind, SyncErrorKind.invalidRemote);
    expect(e.message, contains('not valid'));
    expect(
      SyncError.invalidRemote(StateError('x')).message,
      contains('not valid'),
    );
  });

  test('equality compares kind, message, reason and type', () {
    expect(
      syncErrorOf(const StorageNetworkError('a')),
      syncErrorOf(const StorageNetworkError('a')),
    );
    expect(
      syncErrorOf(const StorageNetworkError('a')),
      isNot(syncErrorOf(const StorageNetworkError('b'))),
    );
  });
}
