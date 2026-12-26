/// Helpers around [SnapshotName]: partial names, filtering and sorting.
library;

import '../models/snapshot_name.dart';

/// Prefix of in-progress snapshot folders (R4.3).
const String partialPrefix = '.partial-';

abstract final class PartialSnapshot {
  /// `.partial-<snapshot name>`
  static String folderNameFor(SnapshotName name) =>
      '$partialPrefix${name.folderName}';

  /// Returns the snapshot name inside a `.partial-` folder name, or null.
  static SnapshotName? tryParse(String folderName) {
    if (!folderName.startsWith(partialPrefix)) return null;
    return SnapshotName.tryParse(folderName.substring(partialPrefix.length));
  }
}

/// Keeps only valid snapshot names. Partial and unrecognized names are
/// ignored (R5.3). Input order is preserved.
List<SnapshotName> filterSnapshots(Iterable<String> folderNames) {
  final List<SnapshotName> out = <SnapshotName>[];
  for (final String n in folderNames) {
    final SnapshotName? s = SnapshotName.tryParse(n);
    if (s != null) out.add(s);
  }
  return out;
}

/// Newest first: the reverse of the ascending order (R5.1, R5.4).
List<SnapshotName> sortNewestFirst(Iterable<SnapshotName> names) {
  final List<SnapshotName> list = List<SnapshotName>.of(names);
  list.sort((SnapshotName a, SnapshotName b) => b.compareTo(a));
  return list;
}
