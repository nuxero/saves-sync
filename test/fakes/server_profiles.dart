/// What a server does that the client cannot hide (spec `webdav-compat`,
/// WC2.3, design 7.2). Each field has a row in the compatibility table of
/// `docs/webdav.md`, with the same reason. No other test code may branch on
/// the server.
final class ServerProfile {
  const ServerProfile({
    this.storesNamesAsNfc = false,
    this.refusedNameEndings = const <String>[],
    this.hidesDotNames = false,
  });

  /// A `Depth: 1` listing leaves out names that start with a dot, while
  /// `stat` and `download` still find them. nginx with `dav-ext`. The app's
  /// "Test connection" fails on such a server (F3).
  final bool hidesDotNames;

  /// The server stores names in Unicode NFC, so a listing shows `é` (one
  /// code point) for a name that was uploaded as `e` + U+0301. `stat` of the
  /// uploaded form still works. Nextcloud.
  final bool storesNamesAsNfc;

  /// Name endings the server refuses with 400. Nextcloud refuses `.part`
  /// ("is a forbidden file type").
  final List<String> refusedNameEndings;

  bool refuses(String name) => refusedNameEndings.any(name.endsWith);

  /// The name a listing shows for a file uploaded as [name], or null when
  /// the listing leaves it out.
  String? listedName(String name) {
    if (hidesDotNames && name.startsWith('.')) return null;
    return storesNamesAsNfc ? name.replaceAll('e\u0301', '\u00e9') : name;
  }
}

/// Profiles by `WEBDAV_TEST_SERVER`. An unknown name (a manual run) gets the
/// default, the strictest expectation.
const Map<String, ServerProfile> serverProfiles = <String, ServerProfile>{
  'rclone': ServerProfile(),
  'apache': ServerProfile(),
  'nginx': ServerProfile(hidesDotNames: true),
  'nextcloud': ServerProfile(
    storesNamesAsNfc: true,
    refusedNameEndings: <String>['.part'],
  ),
};

ServerProfile profileOf(String? server) =>
    serverProfiles[server] ?? const ServerProfile();
