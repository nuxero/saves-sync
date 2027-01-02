import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/domain/rules/folder_overlap.dart';
import 'package:save_sync/engine/sync_error.dart';

void main() {
  test('each fixed error has its kind and a message that names an action', () {
    final List<(SyncError, SyncErrorKind, String)>
    rows = <(SyncError, SyncErrorKind, String)>[
      (SyncError.operationBusy, SyncErrorKind.operationBusy, 'Wait'),
      (
        SyncError.deviceNameMissing,
        SyncErrorKind.deviceNameMissing,
        'Set a device name',
      ),
      (SyncError.snapshotExists, SyncErrorKind.snapshotExists, 'push again'),
      (SyncError.sourceChanged, SyncErrorKind.sourceChanged, 'push again'),
      (SyncError.targetTooLarge, SyncErrorKind.tooLarge, '100,000'),
      (SyncError.sizeUnknown, SyncErrorKind.other, 'Pick the folder'),
      (SyncError.journalUnavailable, SyncErrorKind.other, 'Free some space'),
    ];
    for (final (SyncError e, SyncErrorKind k, String hint) in rows) {
      expect(e.kind, k);
      expect(e.message, contains(hint), reason: e.message);
    }
  });

  test('verifyFailed names the count, singular and plural', () {
    expect(SyncError.verifyFailed(1).message, contains('1 file missing'));
    expect(SyncError.verifyFailed(3).message, contains('3 files missing'));
    expect(SyncError.verifyFailed(3).kind, SyncErrorKind.verifyFailed);
  });

  group('foldersOverlap', () {
    final Map<FolderRelation, String> expected = <FolderRelation, String>{
      FolderRelation.same: 'is the same folder as',
      FolderRelation.aInsideB: 'is inside the storage folder remote',
      FolderRelation.bInsideA: 'is inside the target folder',
      FolderRelation.unknown: 'cannot tell',
    };
    for (final MapEntry<FolderRelation, String> e in expected.entries) {
      test('${e.key.name} names the label and the remote', () {
        final SyncError err = SyncError.foldersOverlap(
          e.key,
          gameLabel: 'Hades',
          remoteName: 'SSD',
        );
        expect(err.kind, SyncErrorKind.foldersOverlap);
        expect(err.overlap, e.key);
        expect(err.message, contains('"Hades"'));
        expect(err.message, contains('"SSD"'));
        expect(err.message, contains(e.value));
        expect(err.message, contains('Pick'));
      });
    }

    test('equality includes the relation', () {
      SyncError of(FolderRelation r) =>
          SyncError.foldersOverlap(r, gameLabel: 'a', remoteName: 'b');
      expect(of(FolderRelation.same), of(FolderRelation.same));
      expect(of(FolderRelation.same), isNot(of(FolderRelation.unknown)));
    });
  });
}
