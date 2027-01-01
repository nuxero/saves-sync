/// Finds a game, its remote and its game folder in the configuration
/// (spec `snapshot-listing`, SL2.5, design 4.2).
library;

import '../domain/models/app_config.dart';
import '../domain/models/game.dart';
import '../domain/models/remote.dart';
import '../domain/rules/game_folder_name.dart';
import '../platform/storage_common.dart';
import 'sync_error.dart';

final class GameTarget {
  final Game game;
  final Remote remote;

  /// `RelPath([gameFolderName(label)])`.
  final RelPath gameFolder;

  const GameTarget(this.game, this.remote, this.gameFolder);
}

sealed class GameTargetResult {
  const GameTargetResult();
}

final class GameTargetFound extends GameTargetResult {
  final GameTarget target;
  const GameTargetFound(this.target);
}

final class GameTargetError extends GameTargetResult {
  final SyncError error;
  const GameTargetError(this.error);
}

/// Pure. Order: game, remote, folder name.
GameTargetResult resolveGame(AppConfig config, String gameId) {
  Game? game;
  for (final Game g in config.games) {
    if (g.id == gameId) {
      game = g;
      break;
    }
  }
  if (game == null) return const GameTargetError(SyncError.gameMissing);
  Remote? remote;
  for (final Remote r in config.remotes) {
    if (r.id == game.remoteId) {
      remote = r;
      break;
    }
  }
  if (remote == null) return const GameTargetError(SyncError.remoteMissing);
  final String folder = gameFolderName(game.label);
  if (folder.isEmpty) {
    return const GameTargetError(SyncError.invalidGameFolderName);
  }
  return GameTargetFound(GameTarget(game, remote, RelPath(<String>[folder])));
}
