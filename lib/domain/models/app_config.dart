import 'package:meta/meta.dart';

import 'device_settings.dart';
import 'game.dart';
import 'json_helpers.dart';
import 'remote.dart';

/// Everything persisted in the local config file.
@immutable
final class AppConfig {
  final DeviceSettings device;
  final List<Remote> remotes;
  final List<Game> games;

  AppConfig({
    this.device = const DeviceSettings(),
    Iterable<Remote> remotes = const <Remote>[],
    Iterable<Game> games = const <Game>[],
  }) : remotes = List<Remote>.unmodifiable(remotes),
       games = List<Game>.unmodifiable(games);

  static final AppConfig empty = AppConfig();

  AppConfig copyWith({
    DeviceSettings? device,
    Iterable<Remote>? remotes,
    Iterable<Game>? games,
  }) => AppConfig(
    device: device ?? this.device,
    remotes: remotes ?? this.remotes,
    games: games ?? this.games,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'device': device.toJson(),
    'remotes': remotes.map((Remote r) => r.toJson()).toList(),
    'games': games.map((Game g) => g.toJson()).toList(),
  };

  /// Reads the document body (without `schemaVersion`). Unknown keys are
  /// ignored; missing sections are empty.
  factory AppConfig.fromJson(Map<String, Object?> json) {
    final Object? device = json['device'];
    final Object? remotes = json['remotes'];
    final Object? games = json['games'];
    return AppConfig(
      device: device == null
          ? const DeviceSettings()
          : DeviceSettings.fromJson(asObject(device, 'device')),
      remotes: remotes == null
          ? const <Remote>[]
          : asList(
              remotes,
              'remotes',
            ).map((Object? e) => Remote.fromJson(asObject(e, 'remote'))),
      games: games == null
          ? const <Game>[]
          : asList(
              games,
              'games',
            ).map((Object? e) => Game.fromJson(asObject(e, 'game'))),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is AppConfig &&
      other.device == device &&
      _listEq(other.remotes, remotes) &&
      _listEq(other.games, games);

  @override
  int get hashCode =>
      Object.hash(device, Object.hashAll(remotes), Object.hashAll(games));

  static bool _listEq<T>(List<T> a, List<T> b) {
    if (a.length != b.length) return false;
    for (int i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}
