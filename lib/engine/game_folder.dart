/// Sorts the entries of a game folder (spec `snapshot-listing`, SL4.2 to
/// SL4.4, design 6.1). Pure. `remote-retention` reuses it for R7.4.
library;

import '../domain/models/snapshot_name.dart';
import '../domain/rules/snapshot_naming.dart';
import '../platform/remote_storage.dart';
import '../platform/storage_common.dart';

final class GameFolderContents {
  /// Newest first, no duplicates.
  final List<SnapshotName> snapshots;

  /// Names inside `.partial-` folders, newest first, no duplicates.
  final List<SnapshotName> partials;

  /// Entries that are neither a snapshot nor a partial snapshot.
  final int ignored;

  const GameFolderContents(this.snapshots, this.partials, this.ignored);
}

/// A snapshot is a folder whose name `SnapshotName.tryParse` accepts. A
/// partial is a folder whose name `PartialSnapshot.tryParse` accepts. Files
/// and every other name are ignored. A name that appears twice counts once.
GameFolderContents classifyGameFolder(Iterable<RemoteEntry> entries) {
  final Set<SnapshotName> snapshots = <SnapshotName>{};
  final Set<SnapshotName> partials = <SnapshotName>{};
  int ignored = 0;
  for (final RemoteEntry e in entries) {
    if (e.type == EntryType.directory) {
      final SnapshotName? s = SnapshotName.tryParse(e.name);
      if (s != null) {
        snapshots.add(s);
        continue;
      }
      final SnapshotName? p = PartialSnapshot.tryParse(e.name);
      if (p != null) {
        partials.add(p);
        continue;
      }
    }
    ignored++;
  }
  return GameFolderContents(
    List<SnapshotName>.unmodifiable(sortNewestFirst(snapshots)),
    List<SnapshotName>.unmodifiable(sortNewestFirst(partials)),
    ignored,
  );
}
