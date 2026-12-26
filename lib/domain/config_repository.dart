import 'models/app_config.dart';

/// Thrown when the stored config was written by a newer app version.
/// The app must not overwrite it.
class ConfigTooNewException implements Exception {
  final int found;
  final int supported;
  const ConfigTooNewException(this.found, this.supported);

  String get message =>
      'This config was written by a newer version of the app '
      '(format $found, this app reads up to $supported). '
      'Update the app to continue.';

  @override
  String toString() => 'ConfigTooNewException: $message';
}

/// Local persistence of [AppConfig]. Passwords are never stored here.
abstract interface class ConfigRepository {
  /// Returns the stored config, or an empty one on first run.
  Future<AppConfig> load();

  /// Replaces the whole document.
  Future<void> save(AppConfig config);

  /// Reads, applies [change] and writes, as one serialized step.
  Future<AppConfig> update(AppConfig Function(AppConfig current) change);
}
