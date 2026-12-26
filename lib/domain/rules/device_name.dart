/// Device name rule (R1.2): 1 to 24 characters of `a-z`, `0-9` and `-`.
library;

import 'ascii.dart';

const int deviceNameMaxLength = 24;

final RegExp _validDeviceName = RegExp(r'^[a-z0-9-]{1,24}$');

/// Converts `A-Z` to lowercase. Does not trim or remove anything.
///
/// ASCII-only on purpose: `String.toLowerCase` differs between Dart runtimes
/// for characters such as the dotted capital I.
String normalizeDeviceName(String input) => asciiLowercase(input);

/// True when [name] is already a valid, normalized device name.
bool isValidDeviceName(String name) => _validDeviceName.hasMatch(name);

/// Result of [validateDeviceName].
sealed class DeviceNameResult {
  const DeviceNameResult();

  bool get isValid => this is DeviceNameValid;
}

final class DeviceNameValid extends DeviceNameResult {
  /// The normalized name.
  final String name;
  const DeviceNameValid(this.name);

  @override
  bool operator ==(Object other) =>
      other is DeviceNameValid && other.name == name;

  @override
  int get hashCode => name.hashCode;
}

sealed class DeviceNameError extends DeviceNameResult {
  const DeviceNameError();

  /// Plain-language message for the user.
  String get message;
}

final class DeviceNameEmpty extends DeviceNameError {
  const DeviceNameEmpty();

  @override
  String get message => 'Enter a device name.';

  @override
  bool operator ==(Object other) => other is DeviceNameEmpty;

  @override
  int get hashCode => 1;
}

final class DeviceNameTooLong extends DeviceNameError {
  final int length;
  const DeviceNameTooLong(this.length);

  @override
  String get message =>
      'Use at most $deviceNameMaxLength characters (now $length).';

  @override
  bool operator ==(Object other) =>
      other is DeviceNameTooLong && other.length == length;

  @override
  int get hashCode => length.hashCode;
}

final class DeviceNameInvalidChars extends DeviceNameError {
  /// Distinct offending characters, in order of first appearance.
  final List<String> characters;
  const DeviceNameInvalidChars(this.characters);

  @override
  String get message =>
      'Use only letters a-z, digits and "-". Not allowed: '
      '${characters.map(_describe).join(', ')}.';

  @override
  bool operator ==(Object other) =>
      other is DeviceNameInvalidChars &&
      other.characters.length == characters.length &&
      Iterable<int>.generate(characters.length)
          .every((i) => characters[i] == other.characters[i]);

  @override
  int get hashCode => Object.hashAll(characters);
}

String _describe(String char) {
  if (char == ' ') return 'space';
  final int rune = char.runes.first;
  final bool printable =
      rune > 0x20 && rune != 0x7f && !(rune >= 0x80 && rune < 0xa0);
  // Combining marks and other invisible characters are shown by code point.
  final bool combining = rune >= 0x300 && rune <= 0x36f;
  if (!printable || combining) {
    return 'U+${rune.toRadixString(16).toUpperCase().padLeft(4, '0')}';
  }
  return '"$char"';
}

/// Normalizes [input], then checks it. Check order: empty, invalid
/// characters, too long.
DeviceNameResult validateDeviceName(String input) {
  final String name = normalizeDeviceName(input);
  if (name.isEmpty) return const DeviceNameEmpty();

  final List<String> bad = <String>[];
  for (final int rune in name.runes) {
    final String char = String.fromCharCode(rune);
    final bool ok =
        (rune >= 0x61 && rune <= 0x7a) ||
        (rune >= 0x30 && rune <= 0x39) ||
        rune == 0x2d;
    if (!ok && !bad.contains(char)) bad.add(char);
  }
  if (bad.isNotEmpty) return DeviceNameInvalidChars(bad);

  if (name.length > deviceNameMaxLength) return DeviceNameTooLong(name.length);
  return DeviceNameValid(name);
}
