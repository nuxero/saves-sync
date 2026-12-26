import 'package:meta/meta.dart';

/// Settings of this device. [deviceName] is null until the user sets it.
@immutable
final class DeviceSettings {
  final String? deviceName;

  const DeviceSettings({this.deviceName});

  DeviceSettings copyWith({String? deviceName}) =>
      DeviceSettings(deviceName: deviceName ?? this.deviceName);

  Map<String, Object?> toJson() => <String, Object?>{'deviceName': deviceName};

  factory DeviceSettings.fromJson(Map<String, Object?> json) {
    final Object? name = json['deviceName'];
    if (name != null && name is! String) {
      throw const FormatException('deviceName must be a string');
    }
    return DeviceSettings(deviceName: name as String?);
  }

  @override
  bool operator ==(Object other) =>
      other is DeviceSettings && other.deviceName == deviceName;

  @override
  int get hashCode => deviceName.hashCode;

  @override
  String toString() => 'DeviceSettings($deviceName)';
}
