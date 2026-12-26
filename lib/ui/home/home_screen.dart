import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../providers.dart';
import '../settings/settings_screen.dart';

/// Placeholder home screen. The real one comes with `controller-ui`.
class HomeScreen extends ConsumerWidget {
  const HomeScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final String name =
        ref.watch(appConfigProvider).value?.device.deviceName ?? '';
    return Scaffold(
      appBar: AppBar(
        title: const Text('Save Sync'),
        actions: <Widget>[
          IconButton(
            key: const Key('openSettings'),
            tooltip: 'Settings',
            icon: const Icon(Icons.settings),
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(builder: (_) => const SettingsScreen()),
            ),
          ),
        ],
      ),
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            const Text('No games yet.'),
            const SizedBox(height: 8),
            Text('This device: $name', key: const Key('deviceNameLabel')),
          ],
        ),
      ),
    );
  }
}
