/// Folder overlap rules (R3.10, R3.11). Pure functions: no file system, no
/// Android calls. The adapters do the I/O (symlinks, portal) and call these.
library;

/// How two folders relate. [unknown] means the app cannot tell; callers treat
/// it as overlapping (R3.11), which [overlaps] does.
enum FolderRelation {
  disjoint,
  same,
  aInsideB,
  bInsideA,
  unknown;

  bool get overlaps => this != FolderRelation.disjoint;
}

/// Compares two folders given as canonical path segments (absolute, symbolic
/// links already resolved). Compares whole segments, never string prefixes, so
/// `/a/saves` is not inside `/a/save`.
///
/// FAT, exFAT, NTFS and Android's emulated storage ignore letter case. When
/// the exact comparison says "disjoint" but a case-insensitive one would not,
/// the result is [FolderRelation.unknown].
FolderRelation compareSegments(List<String> a, List<String> b) {
  final FolderRelation exact = _relation(a, b, (String s) => s);
  if (exact != FolderRelation.disjoint) return exact;
  final FolderRelation folded = _relation(a, b, (String s) => s.toLowerCase());
  return folded == FolderRelation.disjoint
      ? FolderRelation.disjoint
      : FolderRelation.unknown;
}

FolderRelation _relation(
  List<String> a,
  List<String> b,
  String Function(String) key,
) {
  final int n = a.length < b.length ? a.length : b.length;
  for (int i = 0; i < n; i++) {
    if (key(a[i]) != key(b[i])) return FolderRelation.disjoint;
  }
  if (a.length == b.length) return FolderRelation.same;
  return a.length > b.length
      ? FolderRelation.aInsideB
      : FolderRelation.bInsideA;
}

const String externalStorageAuthority = 'com.android.externalstorage.documents';

/// A parsed Android tree URI.
class TreeUri {
  /// `userInfo@host`, or just the host. Lower case.
  final String authority;

  /// The document ID of the tree root, decoded (`primary:Saves/Hades`).
  final String documentId;

  const TreeUri(this.authority, this.documentId);

  /// Null when [text] is not a tree URI.
  static TreeUri? tryParse(String text) {
    final Uri uri;
    try {
      uri = Uri.parse(text);
    } on FormatException {
      return null;
    }
    if (uri.scheme != 'content' || uri.host.isEmpty) return null;
    final List<String> segs = uri.pathSegments;
    // `/tree/<id>` or `/tree/<id>/document/<id>`.
    if (segs.length < 2 || segs[0] != 'tree' || segs[1].isEmpty) return null;
    if (segs.length > 2 && (segs.length != 4 || segs[2] != 'document')) {
      return null;
    }
    final String authority = uri.userInfo.isEmpty
        ? uri.host
        : '${uri.userInfo}@${uri.host}';
    return TreeUri(authority.toLowerCase(), segs[1]);
  }
}

/// Compares two tree URIs without calling Android.
///
/// - Different providers: [FolderRelation.unknown]. Two providers can show the
///   same storage.
/// - The external storage provider (internal storage, SD cards, USB drives):
///   compares the volume and the path in the document ID `<volume>:<path>`.
///   The `home` volume is `primary:Documents`.
/// - Any other provider: `same` for equal document IDs, else `unknown`.
FolderRelation compareTreeUris(String a, String b) {
  final TreeUri? ta = TreeUri.tryParse(a);
  final TreeUri? tb = TreeUri.tryParse(b);
  if (ta == null || tb == null) return FolderRelation.unknown;
  if (ta.authority != tb.authority) return FolderRelation.unknown;
  if (ta.authority == externalStorageAuthority ||
      ta.authority.endsWith('@$externalStorageAuthority')) {
    final ({String volume, List<String> path})? da = _externalId(ta.documentId);
    final ({String volume, List<String> path})? db = _externalId(tb.documentId);
    if (da == null || db == null) return FolderRelation.unknown;
    if (da.volume != db.volume) {
      // Volume IDs are UUIDs or `primary`; they are not case-folded because a
      // different UUID is a different drive.
      return FolderRelation.disjoint;
    }
    return compareSegments(da.path, db.path);
  }
  return ta.documentId == tb.documentId
      ? FolderRelation.same
      : FolderRelation.unknown;
}

({String volume, List<String> path})? _externalId(String id) {
  final int i = id.indexOf(':');
  if (i <= 0) return null;
  String volume = id.substring(0, i);
  final List<String> path = id
      .substring(i + 1)
      .split('/')
      .where((String s) => s.isNotEmpty)
      .toList();
  if (volume == 'home') {
    volume = 'primary';
    path.insert(0, 'Documents');
  }
  return (volume: volume, path: path);
}
