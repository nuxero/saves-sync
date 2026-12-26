/// Shared ASCII helpers for the naming rules.
library;

/// Lowercases only `A-Z`. Unicode lowercasing is avoided on purpose so that
/// every device and Dart version derives the same folder name (design D1).
String asciiLowercase(String input) {
  final StringBuffer out = StringBuffer();
  for (final int unit in input.codeUnits) {
    out.writeCharCode(unit >= 0x41 && unit <= 0x5a ? unit + 0x20 : unit);
  }
  return out.toString();
}
