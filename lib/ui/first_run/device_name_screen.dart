import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../domain/rules/device_name.dart';
import '../device_name_field.dart';
import '../providers.dart';

/// Shown alone on first start until a valid device name is saved (R1.1).
class DeviceNameScreen extends ConsumerStatefulWidget {
  const DeviceNameScreen({super.key});

  @override
  ConsumerState<DeviceNameScreen> createState() => _DeviceNameScreenState();
}

class _DeviceNameScreenState extends ConsumerState<DeviceNameScreen> {
  DeviceNameResult _result = const DeviceNameEmpty();
  bool _saving = false;
  String? _error;

  Future<void> _save() async {
    final DeviceNameResult r = _result;
    if (r is! DeviceNameValid || _saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await ref.read(appConfigProvider.notifier).setDeviceName(r.name);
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
      appBar: AppBar(
        title: const Text('Name this device'),
        automaticallyImplyLeading: false,
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 480),
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                const Text(
                  'Snapshots are named after the device that created them. '
                  'Pick a short name such as "laptop" or "handheld".',
                ),
                const SizedBox(height: 16),
                DeviceNameField(
                  onChanged: (DeviceNameResult r) =>
                      setState(() => _result = r),
                  onSubmitted: _save,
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
                  key: const Key('saveDeviceName'),
                  onPressed: _result.isValid && !_saving ? _save : null,
                  child: const Text('Continue'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
