import 'package:meta/meta.dart';

import '../rules/device_name.dart';

final RegExp _snapshotPattern = RegExp(
  r'^([0-9]{4})-([0-9]{2})-([0-9]{2})_([0-9]{2})-([0-9]{2})-([0-9]{2})_([a-z0-9-]{1,24})$',
);

/// Name of a snapshot folder: `YYYY-MM-DD_HH-MM-SS_<device-name>`, UTC.
///
/// The ordering is ascending by timestamp, then by device name (R5.4).
@immutable
final class SnapshotName implements Comparable<SnapshotName> {
  /// UTC, whole seconds.
  final DateTime timestamp;
  final String deviceName;

  /// Converts [timestamp] to UTC and drops fractions of a second.
  /// [deviceName] must already be a valid, normalized device name.
  SnapshotName(DateTime timestamp, this.deviceName)
    : timestamp = _truncate(timestamp) {
    if (!isValidDeviceName(deviceName)) {
      throw ArgumentError.value(
        deviceName,
        'deviceName',
        'invalid device name',
      );
    }
  }

  static DateTime _truncate(DateTime t) {
    final DateTime u = t.toUtc();
    if (u.year < 1 || u.year > 9999) {
      throw ArgumentError.value(t, 'timestamp', 'year must be 1 to 9999');
    }
    return DateTime.utc(u.year, u.month, u.day, u.hour, u.minute, u.second);
  }

  static String _p(int v, int width) => v.toString().padLeft(width, '0');

  /// The folder name, for example `2025-01-12_14-30-05_handheld`.
  String get folderName {
    final DateTime t = timestamp;
    return '${_p(t.year, 4)}-${_p(t.month, 2)}-${_p(t.day, 2)}_'
        '${_p(t.hour, 2)}-${_p(t.minute, 2)}-${_p(t.second, 2)}_$deviceName';
  }

  /// Parses [folderName]. Returns null for anything that is not an exact,
  /// valid snapshot name (including `.partial-` names). Never throws.
  static SnapshotName? tryParse(String folderName) {
    final RegExpMatch? m = _snapshotPattern.firstMatch(folderName);
    if (m == null) return null;
    final int year = int.parse(m[1]!);
    final int month = int.parse(m[2]!);
    final int day = int.parse(m[3]!);
    final int hour = int.parse(m[4]!);
    final int minute = int.parse(m[5]!);
    final int second = int.parse(m[6]!);
    if (year < 1) return null;
    final DateTime t = DateTime.utc(year, month, day, hour, minute, second);
    // DateTime rolls invalid values over (30 Feb becomes 2 Mar); reject that.
    if (t.year != year ||
        t.month != month ||
        t.day != day ||
        t.hour != hour ||
        t.minute != minute ||
        t.second != second) {
      return null;
    }
    return SnapshotName(t, m[7]!);
  }

  @override
  int compareTo(SnapshotName other) {
    final int byTime = timestamp.compareTo(other.timestamp);
    if (byTime != 0) return byTime;
    return deviceName.compareTo(other.deviceName);
  }

  @override
  bool operator ==(Object other) =>
      other is SnapshotName &&
      other.timestamp == timestamp &&
      other.deviceName == deviceName;

  @override
  int get hashCode => Object.hash(timestamp, deviceName);

  @override
  String toString() => folderName;
}
