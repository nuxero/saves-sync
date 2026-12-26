import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../domain/rules/ascii.dart';
import '../domain/rules/device_name.dart';

/// Converts `A-Z` to lowercase while typing (R1.2). Same length, so the cursor
/// stays where it is.
class LowercaseFormatter extends TextInputFormatter {
  const LowercaseFormatter();

  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) => newValue.copyWith(text: asciiLowercase(newValue.text));
}

/// Text field for a device name with live validation. Shared by the first-run
/// and settings screens.
class DeviceNameField extends StatefulWidget {
  final String initialValue;
  final ValueChanged<DeviceNameResult> onChanged;
  final VoidCallback? onSubmitted;

  const DeviceNameField({
    super.key,
    this.initialValue = '',
    required this.onChanged,
    this.onSubmitted,
  });

  @override
  State<DeviceNameField> createState() => _DeviceNameFieldState();
}

class _DeviceNameFieldState extends State<DeviceNameField> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initialValue,
  );
  bool _touched = false;

  DeviceNameResult get _result => validateDeviceName(_controller.text);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final DeviceNameResult r = _result;
    return TextField(
      key: const Key('deviceNameField'),
      controller: _controller,
      autofocus: true,
      autocorrect: false,
      enableSuggestions: false,
      textInputAction: TextInputAction.done,
      inputFormatters: const <TextInputFormatter>[LowercaseFormatter()],
      decoration: InputDecoration(
        labelText: 'Device name',
        helperText: 'a-z, 0-9 and "-", up to $deviceNameMaxLength characters',
        errorText: _touched && r is DeviceNameError ? r.message : null,
        border: const OutlineInputBorder(),
      ),
      onChanged: (String _) {
        setState(() => _touched = true);
        widget.onChanged(_result);
      },
      onSubmitted: (String _) => widget.onSubmitted?.call(),
    );
  }
}
