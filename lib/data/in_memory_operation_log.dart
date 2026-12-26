import '../domain/operation_log.dart';

/// Operation log kept in memory. Redacts like the file log. For tests.
class InMemoryOperationLog implements OperationLog {
  final List<LogEntry> _entries = <LogEntry>[];

  @override
  Future<void> add(
    LogLevel level,
    String operation,
    String message, {
    Map<String, String> fields = const <String, String>{},
  }) async {
    final r = redact(message, fields);
    _entries.add(
      LogEntry(
        time: DateTime.now().toUtc(),
        level: level,
        operation: operation,
        message: r.message,
        fields: r.fields,
      ),
    );
  }

  @override
  Future<List<LogEntry>> read({int? limit}) async {
    if (limit != null && limit <= 0) return <LogEntry>[];
    final List<LogEntry> out = _entries.reversed.toList();
    return limit == null || limit >= out.length ? out : out.sublist(0, limit);
  }
}
