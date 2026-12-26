/// Game folder name rule (R3.3) and label validation (R3.5).
library;

import '../models/game.dart';
import 'ascii.dart';

final RegExp _nonAlnumRun = RegExp(r'[^a-z0-9]+');
final RegExp _edgeDashes = RegExp(r'^-+|-+$');

/// Derives the remote folder name from a game label.
///
/// Trim, lowercase (ASCII), replace each run of characters other than
/// `a-z0-9` with `-`, remove `-` at both ends. May return an empty string.
String gameFolderName(String label) {
  final String lowered = asciiLowercase(label.trim());
  return lowered.replaceAll(_nonAlnumRun, '-').replaceAll(_edgeDashes, '');
}

/// True when changing a label from [oldLabel] to [newLabel] changes the
/// folder name (R3.9).
bool folderNameChanges(String oldLabel, String newLabel) =>
    gameFolderName(oldLabel) != gameFolderName(newLabel);

sealed class GameLabelResult {
  const GameLabelResult();
}

final class GameLabelOk extends GameLabelResult {
  final String folderName;
  const GameLabelOk(this.folderName);
}

/// The label is blank.
final class GameLabelEmpty extends GameLabelResult {
  const GameLabelEmpty();
  String get message => 'Enter a label.';
}

/// The label has no letters a-z or digits, so the folder name is empty.
final class GameFolderNameEmpty extends GameLabelResult {
  const GameFolderNameEmpty();
  String get message =>
      'Use at least one letter a-z or digit in the label. '
      'Other characters are not used in the folder name.';
}

/// Another game on the same remote has the same folder name.
final class GameFolderNameDuplicate extends GameLabelResult {
  final String folderName;
  final Game conflictingGame;
  const GameFolderNameDuplicate(this.folderName, this.conflictingGame);
  String get message =>
      'The folder name "$folderName" is already used by '
      '"${conflictingGame.label}" on this remote.';
}

/// Checks [label] for a game on [remoteId]. [otherGames] may contain every
/// game; games on other remotes and the game with [editingGameId] are ignored.
GameLabelResult validateGameLabel({
  required String label,
  required String remoteId,
  required Iterable<Game> otherGames,
  String? editingGameId,
}) {
  if (label.trim().isEmpty) return const GameLabelEmpty();
  final String folder = gameFolderName(label);
  if (folder.isEmpty) return const GameFolderNameEmpty();
  for (final Game g in otherGames) {
    if (g.remoteId != remoteId || g.id == editingGameId) continue;
    if (gameFolderName(g.label) == folder) {
      return GameFolderNameDuplicate(folder, g);
    }
  }
  return GameLabelOk(folder);
}
