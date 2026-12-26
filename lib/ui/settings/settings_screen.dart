import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../domain/rules/device_name.dart';
import '../device_name_field.dart';
import '../providers.dart';

/// Placeholder settings: the device name only (R1.3).
class SettingsScreen extends ConsumerStatefulWidget {
  const SettingsScreen({super.key});

  @override
  ConsumerState<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends ConsumerState<SettingsScreen> {
  late final String _current =
      ref.read(appConfigProvider).requireValue.device.deviceName ?? '';
  late DeviceNameResult _result = validateDeviceName(_current);
  bool _saving = false;
  String? _error;

  bool get _canSave =>
      _result is DeviceNameValid &&
      (_result as DeviceNameValid).name != _current &&
      !_saving;

  Future<void> _save() async {
    final DeviceNameResult r = _result;
    if (r is! DeviceNameValid || !_canSave) return;
    final NavigatorState nav = Navigator.of(context);
    final Route<dynamic>? route = ModalRoute.of(context);
    final ScaffoldMessengerState messenger = ScaffoldMessenger.of(context);
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await ref.read(appConfigProvider.notifier).setDeviceName(r.name);
      messenger.showSnackBar(
        SnackBar(content: Text('Device name changed to "${r.name}".')),
      );
      // Pop only the screen that started this save. The user may have left
      // and opened Settings again while the write ran.
      if (mounted && route != null && route.isCurrent) nav.pop();
    } catch (_) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = 'Could not save the name. Check free storage and try again.';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 480),
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                DeviceNameField(
                  initialValue: _current,
                  onChanged: (DeviceNameResult r) =>
                      setState(() => _result = r),
                  onSubmitted: _save,
                ),
                const SizedBox(height: 8),
                const Text(
                  'A new name applies only to snapshots you push from now on.',
                ),
                if (_error != null) ...<Widget>[
                  const SizedBox(height: 8),
                  Text(
                    _error!,
                    key: const Key('saveError'),
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ],
                const SizedBox(height: 16),
                FilledButton(
                  key: const Key('saveSettings'),
                  onPressed: _canSave ? _save : null,
                  child: const Text('Save'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
