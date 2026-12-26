/// Helpers for reading typed values out of decoded JSON.
library;

String requireString(Map<String, Object?> json, String key) {
  final Object? v = json[key];
  if (v is String) return v;
  throw FormatException('"$key" must be a string');
}

String? optionalString(Map<String, Object?> json, String key) {
  final Object? v = json[key];
  if (v == null) return null;
  if (v is String) return v;
  throw FormatException('"$key" must be a string');
}

int? optionalInt(Map<String, Object?> json, String key) {
  final Object? v = json[key];
  if (v == null) return null;
  if (v is int) return v;
  throw FormatException('"$key" must be an integer');
}

Map<String, Object?> asObject(Object? value, String what) {
  if (value is Map<String, Object?>) return value;
  if (value is Map) return Map<String, Object?>.from(value);
  throw FormatException('$what must be an object');
}

List<Object?> asList(Object? value, String what) {
  if (value is List) return value.cast<Object?>();
  throw FormatException('$what must be a list');
}
