import 'dart:convert';
import 'dart:io';

import '../domain/operation_log.dart';
import 'async_queue.dart';

/// Operation log in a JSON Lines file with a byte cap (R10.5).
///
/// When an append would pass [maxBytes], the oldest whole lines are dropped
/// until the file is at most 80% of the cap. Everything is redacted before it
/// is written. Failures are swallowed so logging never breaks an operation.
class FileOperationLog implements OperationLog {
  static const String fileName = 'operations.log';
  static const int defaultMaxBytes = 1000000;

  /// A single encoded entry never exceeds this.
  static const int maxEntryBytes = 8192;
  static const int _maxFields = 16;
  static const int _maxFieldValue = 500;
  static const int _maxKey = 64;
  static const int _maxMessage = 2000;

  final Directory directory;
  final int maxBytes;
  final DateTime Function() _now;
  final void Function(String line)? secondarySink;
  final AsyncQueue _queue = AsyncQueue();
  int? _size;

  /// [secondarySink] receives the same redacted text that is written to the
  /// file. Nothing unredacted is ever printed.
  FileOperationLog(
    this.directory, {
    this.maxBytes = defaultMaxBytes,
    DateTime Function()? now,
    this.secondarySink,
  }) : _now = now ?? DateTime.now;

  File get _file => File('${directory.path}/$fileName');

  @override
  Future<void> add(
    LogLevel level,
    String operation,
    String message, {
    Map<String, String> fields = const <String, String>{},
  }) {
    final DateTime time = _now().toUtc();
    return _queue.run(() async {
      try {
        final String line = _encode(time, level, operation, message, fields);
        secondarySink?.call(line);
        await _append(utf8.encode('$line\n'));
      } catch (e) {
        // Swallow: logging must not break the caller.
        stderr.writeln('operation log write failed: ${redactText('$e')}');
      }
    });
  }

  String _encode(
    DateTime time,
    LogLevel level,
    String operation,
    String message,
    Map<String, String> fields,
  ) {
    // Cut first so that redaction never runs on huge input. A secret cut in
    // half still matches the patterns, because they match on the key side.
    final r = redact(_cut(message, _maxMessage), <String, String>{
      for (final MapEntry<String, String> e in fields.entries.take(_maxFields))
        _cut(e.key, _maxKey): _cut(e.value, _maxFieldValue),
    });
    final Map<String, String> limited = <String, String>{};
    for (final MapEntry<String, String> e in r.fields.entries.take(
      _maxFields,
    )) {
      limited[_cut(e.key, _maxKey)] = _cut(e.value, _maxFieldValue);
    }
    String encode(String msg, Map<String, String> f) => jsonEncode(
      LogEntry(
        time: time,
        level: level,
        operation: redactText(_cut(operation, _maxKey)),
        message: msg,
        fields: f,
      ).toJson(),
    );

    String line = encode(_cut(r.message, _maxMessage), limited);
    if (utf8.encode(line).length > maxEntryBytes) {
      line = encode(_cut(r.message, 1000), const <String, String>{});
    }
    if (utf8.encode(line).length > maxEntryBytes) {
      line = encode(_cut(r.message, 200), const <String, String>{});
    }
    return line;
  }

  static Future<String> _readText(File f) async =>
      utf8.decode(await f.readAsBytes(), allowMalformed: true);

  static String _cut(String s, int max) =>
      s.length <= max ? s : '${s.substring(0, max)}…';

  Future<void> _append(List<int> bytes) async {
    final File file = _file;
    _size ??= await file.exists() ? await file.length() : 0;
    if (_size! + bytes.length > maxBytes) {
      await _trim(bytes.length);
    }
    await file.writeAsBytes(bytes, mode: FileMode.append, flush: true);
    _size = _size! + bytes.length;
  }

  Future<void> _trim(int incoming) async {
    final File file = _file;
    final int target = (maxBytes * 0.8).floor() - incoming;
    final List<String> lines = await file.exists()
        ? const LineSplitter().convert(await _readText(file))
        : <String>[];
    final List<String> kept = <String>[];
    int total = 0;
    for (final String l in lines.reversed) {
      final int n = utf8.encode(l).length + 1;
      if (total + n > target) break;
      kept.add(l);
      total += n;
    }
    final File tmp = File('${file.path}.tmp');
    await tmp.writeAsString(
      kept.reversed.map((String l) => '$l\n').join(),
      flush: true,
    );
    await tmp.rename(file.path);
    _size = total;
  }

  @override
  Future<List<LogEntry>> read({int? limit}) => _queue.run(() async {
    final File file = _file;
    if (!await file.exists()) return <LogEntry>[];
    final List<String> lines = const LineSplitter().convert(
      await _readText(file),
    );
    final List<LogEntry> out = <LogEntry>[];
    for (final String l in lines.reversed) {
      try {
        out.add(LogEntry.fromJson(jsonDecode(l) as Map<String, Object?>));
      } catch (_) {
        continue; // Half-written or damaged line.
      }
      if (limit != null && out.length >= limit) break;
    }
    return out;
  });
}
