/// Operation log contract and the redaction rule (R9.3, R10.5).
///
/// Rule for every caller, now and in later specs: never pass passwords,
/// request or response headers, request bodies, or URLs with user info into
/// the log. Log the method, the URL without user info, the status code and
/// the error type. [redact] is a second line of defense, not a license.
library;

enum LogLevel { info, warning, error }

class LogEntry {
  /// UTC.
  final DateTime time;
  final LogLevel level;

  /// What ran, such as `config.load` or `push`.
  final String operation;
  final String message;
  final Map<String, String> fields;

  const LogEntry({
    required this.time,
    required this.level,
    required this.operation,
    required this.message,
    this.fields = const <String, String>{},
  });

  Map<String, Object?> toJson() => <String, Object?>{
    't': time.toUtc().toIso8601String(),
    'l': level.name,
    'op': operation,
    'msg': message,
    if (fields.isNotEmpty) 'f': fields,
  };

  /// Throws [FormatException] or [TypeError] on a malformed entry.
  factory LogEntry.fromJson(Map<String, Object?> json) {
    final Object? f = json['f'];
    return LogEntry(
      time: DateTime.parse(json['t']! as String).toUtc(),
      level: LogLevel.values.byName(json['l']! as String),
      operation: json['op']! as String,
      message: json['msg']! as String,
      fields: f == null
          ? const <String, String>{}
          : Map<String, String>.from(f as Map),
    );
  }
}

abstract interface class OperationLog {
  /// Appends an entry. Redacts first. Never throws.
  Future<void> add(
    LogLevel level,
    String operation,
    String message, {
    Map<String, String> fields,
  });

  /// Entries newest first. A [limit] of zero or less returns an empty list.
  Future<List<LogEntry>> read({int? limit});
}

const String redactedMark = '[REDACTED]';

final RegExp _sensitiveKey = RegExp(
  r'pass(word|wd)?|auth|cookie|token|secret|credential|api[-_]?key',
  caseSensitive: false,
);

/// True when a field named [key] must have its value hidden.
bool isSensitiveKey(String key) => _sensitiveKey.hasMatch(key);

final RegExp _headerLine = RegExp(
  r'\b(proxy-authorization|authorization|set-cookie|cookie)\s*:[^\r\n]*',
  caseSensitive: false,
);
final RegExp _bearer = RegExp(r'\bBearer\s+\S+', caseSensitive: false);
final RegExp _basic = RegExp(r'\bBasic\s+([A-Za-z0-9+/]{8,}={0,2})');
// Base64 credentials nearly always have an uppercase letter, digit or symbol
// after the first character; ordinary words such as "Basic settings" do not.
final RegExp _base64Hint = RegExp(r'[A-Z0-9+/=]');
final RegExp _urlUserInfo = RegExp(r'([A-Za-z][A-Za-z0-9+.\-]*://)[^\s/@]+@');
final RegExp _keyValue = RegExp(
  r'(pass(?:word|wd)?|token|secret|api[-_]?key)\s*[=:]\s*[^\s&,;]+',
  caseSensitive: false,
);

/// Removes secrets from free text: credential header lines, `Bearer` and
/// `Basic` credentials, `user:password@` in URLs, and `password=value` style
/// pairs.
String redactText(String text) {
  return text
      .replaceAllMapped(_headerLine, (Match m) => '${m[1]}: $redactedMark')
      .replaceAllMapped(_bearer, (Match m) => 'Bearer $redactedMark')
      .replaceAllMapped(
        _basic,
        (Match m) => _base64Hint.hasMatch(m[1]!.substring(1))
            ? 'Basic $redactedMark'
            : m[0]!,
      )
      .replaceAllMapped(_urlUserInfo, (Match m) => '${m[1]}$redactedMark@')
      .replaceAllMapped(_keyValue, (Match m) => '${m[1]}=$redactedMark');
}

/// Redacts a message and its fields: values of sensitive keys are replaced,
/// other values go through [redactText].
({String message, Map<String, String> fields}) redact(
  String message,
  Map<String, String> fields,
) {
  return (
    message: redactText(message),
    fields: <String, String>{
      for (final MapEntry<String, String> e in fields.entries)
        e.key: isSensitiveKey(e.key) ? redactedMark : redactText(e.value),
    },
  );
}
