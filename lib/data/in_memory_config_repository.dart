import '../domain/config_repository.dart';
import '../domain/models/app_config.dart';
import 'async_queue.dart';

/// Config repository that keeps everything in memory. For tests.
class InMemoryConfigRepository implements ConfigRepository {
  AppConfig _config;
  final AsyncQueue _queue = AsyncQueue();

  /// The current config, without going through the queue. For tests that read
  /// it inside a synchronous callback.
  AppConfig get current => _config;

  /// When set, [load] throws this.
  Object? loadError;

  InMemoryConfigRepository([AppConfig? initial])
    : _config = initial ?? AppConfig.empty;

  @override
  Future<AppConfig> load() => _queue.run(() async {
    if (loadError != null) throw loadError!;
    return _config;
  });

  @override
  Future<void> save(AppConfig config) =>
      _queue.run(() async => _config = config);

  @override
  Future<AppConfig> update(AppConfig Function(AppConfig current) change) =>
      _queue.run(() async => _config = change(_config));
}
