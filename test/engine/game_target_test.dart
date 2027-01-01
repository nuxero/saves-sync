import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/domain/models/app_config.dart';
import 'package:save_sync/domain/models/game.dart';
import 'package:save_sync/engine/game_target.dart';
import 'package:save_sync/engine/sync_error.dart';
import 'package:save_sync/platform/storage_common.dart';

import 'test_support.dart';

void main() {
  test('finds the game, its remote and the folder path', () {
    final GameTargetResult r = resolveGame(testConfig(), 'g1');
    expect(r, isA<GameTargetFound>());
    final GameTarget t = (r as GameTargetFound).target;
    expect(t.game, testGame);
    expect(t.remote, testRemote);
    expect(t.gameFolder, RelPath(<String>[testGameFolder]));
  });

  test('gameMissing when the ID is not in the config', () {
    final GameTargetResult r = resolveGame(testConfig(), 'nope');
    expect((r as GameTargetError).error.kind, SyncErrorKind.gameMissing);
    expect(
      (resolveGame(AppConfig.empty, 'g1') as GameTargetError).error.kind,
      SyncErrorKind.gameMissing,
    );
  });

  test('remoteMissing when no remote has the remoteId', () {
    final AppConfig c = AppConfig(
      remotes: const <Never>[],
      games: const <Game>[testGame],
    );
    expect(
      (resolveGame(c, 'g1') as GameTargetError).error.kind,
      SyncErrorKind.remoteMissing,
    );
    final AppConfig other = testConfig(
      game: testGame.copyWith(remoteId: 'other'),
    );
    expect(
      (resolveGame(other, 'g1') as GameTargetError).error.kind,
      SyncErrorKind.remoteMissing,
    );
  });

  test('invalidGameFolderName when the label gives an empty name', () {
    final AppConfig c = testConfig(game: testGame.copyWith(label: '!!! ???'));
    expect(
      (resolveGame(c, 'g1') as GameTargetError).error.kind,
      SyncErrorKind.invalidGameFolderName,
    );
  });

  test('game is checked before remote, remote before folder name', () {
    final AppConfig c = AppConfig(
      games: <Game>[testGame.copyWith(label: '???')],
    );
    expect(
      (resolveGame(c, 'g1') as GameTargetError).error.kind,
      SyncErrorKind.remoteMissing,
    );
  });
}
