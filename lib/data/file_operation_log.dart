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

  /// Smallest cap that still fits a minimal entry.
  static const int minMaxBytes = 512;

  /// A single encoded entry never exceeds this (nor half of [maxBytes]).
  static const int maxEntryBytes = 8192;
  static const int _maxFields = 16;
  static const int _maxFieldValue = 500;
  static const int _maxKey = 64;
  static const int _maxMessage = 2000;

  /// Input longer than this is cut before redaction, so the regular
  /// expressions never run on huge strings.
  static const int _maxRawInput = 16384;

  final Directory directory;
  final int maxBytes;
  final DateTime Function() _now;
  final void Function(String line)? secondarySink;
  final AsyncQueue _queue = AsyncQueue();
  int? _size;
  bool _needsLeadingNewline = false;

  /// [secondarySink] receives the same redacted text that is written to the
  /// file. Nothing unredacted is ever printed.
  FileOperationLog(
    this.directory, {
    this.maxBytes = defaultMaxBytes,
    DateTime Function()? now,
    this.secondarySink,
  }) : _now = now ?? DateTime.now {
    if (maxBytes < minMaxBytes) {
      throw ArgumentError.value(
        maxBytes,
        'maxBytes',
        'must be at least $minMaxBytes',
      );
    }
  }

  File get _file => File('${directory.path}/$fileName');

  int get _entryLimit =>
      maxEntryBytes < maxBytes ~/ 2 ? maxEntryBytes : maxBytes ~/ 2;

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

  /// Cuts overlong raw input before redaction. The last whitespace-separated
  /// token is dropped when something was cut, because a half token such as
  /// `https://user:pass` (the `@` is gone) would not be recognized as a secret.
  static String _precut(String s) {
    if (s.length <= _maxRawInput) return s;
    final String head = s.substring(0, _maxRawInput);
    final int lastSpace = head.lastIndexOf(RegExp(r'\s'));
    return lastSpace < 0 ? '' : head.substring(0, lastSpace);
  }

  /// Cuts text that is already redacted, so it cannot expose anything.
  static String _cut(String s, int max) =>
      s.length <= max ? s : '${s.substring(0, max)}…';

  String _encode(
    DateTime time,
    LogLevel level,
    String operation,
    String message,
    Map<String, String> fields,
  ) {
    final r = redact(_precut(message), <String, String>{
      for (final MapEntry<String, String> e in fields.entries.take(_maxFields))
        _cut(e.key, _maxKey): _precut(e.value),
    });
    final String op = _cut(redactText(_precut(operation)), _maxKey);
    final Map<String, String> limited = <String, String>{
      for (final MapEntry<String, String> e in r.fields.entries)
        e.key: _cut(e.value, _maxFieldValue),
    };

    String encode(String o, String msg, Map<String, String> f) => jsonEncode(
      LogEntry(
        time: time,
        level: level,
        operation: o,
        message: msg,
        fields: f,
      ).toJson(),
    );

    // Try smaller forms until the encoded entry fits.
    final List<String Function()> attempts = <String Function()>[
      () => encode(op, _cut(r.message, _maxMessage), limited),
      () => encode(op, _cut(r.message, 1000), const <String, String>{}),
      () => encode(op, _cut(r.message, 200), const <String, String>{}),
      () => encode(_cut(op, 16), _cut(r.message, 20), const <String, String>{}),
      () => encode('log', '', const <String, String>{}),
    ];
    String line = '';
    for (final String Function() attempt in attempts) {
      line = attempt();
      if (utf8.encode(line).length <= _entryLimit) break;
    }
    return line;
  }

  static Future<String> _readText(File f) async =>
      utf8.decode(await f.readAsBytes(), allowMalformed: true);

  Future<void> _prepare() async {
    if (_size != null) return;
    final File file = _file;
    if (!await file.exists()) {
      _size = 0;
      _needsLeadingNewline = false;
      return;
    }
    final RandomAccessFile raf = await file.open();
    try {
      final int length = await raf.length();
      _size = length;
      if (length == 0) {
        _needsLeadingNewline = false;
      } else {
        // A crash can leave a half-written line without a newline. Start the
        // next entry on a fresh line so it is not glued to the fragment.
        await raf.setPosition(length - 1);
        _needsLeadingNewline = (await raf.readByte()) != 0x0a;
      }
    } finally {
      await raf.close();
    }
  }

  Future<void> _append(List<int> entry) async {
    final File file = _file;
    await _prepare();
    List<int> bytes = entry;
    if (_needsLeadingNewline) bytes = <int>[0x0a, ...entry];
    try {
      if (_size! + bytes.length > maxBytes) {
        await _trim(entry.length);
        bytes = entry;
      }
      await file.writeAsBytes(bytes, mode: FileMode.append, flush: true);
      _size = _size! + bytes.length;
      _needsLeadingNewline = false;
    } catch (_) {
      // Bytes may or may not have been written. Look at the file next time.
      _size = null;
      rethrow;
    }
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
    _needsLeadingNewline = false;
  }

  @override
  Future<List<LogEntry>> read({int? limit}) => _queue.run(() async {
    if (limit != null && limit <= 0) return <LogEntry>[];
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
