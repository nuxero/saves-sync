import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../domain/config_repository.dart';
import '../domain/models/app_config.dart';
import 'first_run/device_name_screen.dart';
import 'home/home_screen.dart';
import 'providers.dart';

class SaveSyncApp extends StatelessWidget {
  const SaveSyncApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Save Sync',
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.indigo),
        useMaterial3: true,
      ),
      home: const _Root(),
    );
  }
}

/// Chooses the first screen: loading, error, first-run name prompt or home.
class _Root extends ConsumerWidget {
  const _Root();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final AsyncValue<AppConfig> config = ref.watch(appConfigProvider);
    return config.when(
      loading: () =>
          const Scaffold(body: Center(child: CircularProgressIndicator())),
      error: (Object error, StackTrace _) => _ErrorScreen(
        message: error is ConfigTooNewException
            ? error.message
            : 'The settings could not be read. Restart the app. '
                  'If this keeps happening, check free storage.',
        onRetry: error is ConfigTooNewException
            ? null
            : () => ref.invalidate(appConfigProvider),
      ),
      data: (AppConfig c) => c.device.deviceName == null
          ? const DeviceNameScreen()
          : const HomeScreen(),
    );
  }
}

class _ErrorScreen extends StatelessWidget {
  final String message;
  final VoidCallback? onRetry;
  const _ErrorScreen({required this.message, this.onRetry});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(
                message,
                key: const Key('errorMessage'),
                textAlign: TextAlign.center,
              ),
              if (onRetry != null) ...<Widget>[
                const SizedBox(height: 16),
                FilledButton(
                  onPressed: onRetry,
                  child: const Text('Try again'),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
