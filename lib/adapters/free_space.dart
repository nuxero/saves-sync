/// Free space on Linux through `df` (FA5.9, design 3.5).
library;

import 'dart:async';
import 'dart:io';

typedef DfRunner = Future<ProcessResult> Function(String path);

Future<ProcessResult> _runDf(String path) => Process.run(
  'df',
  <String>['-Pk', '--', path],
  environment: <String, String>{'LC_ALL': 'C'},
  includeParentEnvironment: true,
).timeout(const Duration(seconds: 5));

final RegExp _dfLine = RegExp(
  r'^(.*?)\s+(\d+)\s+(\d+)\s+(\d+)\s+(?:\d+%|-)\s+(.*)$',
);

/// Available bytes from `df -Pk` output, or null when the output is not
/// usable. Reads the numbers by position from the first number onward, so file
/// system names and mount points with spaces do not matter.
int? parseDfAvailableBytes(String output) {
  final List<String> lines = output
      .split('\n')
      .where((String l) => l.trim().isNotEmpty)
      .toList();
  if (lines.length < 2) return null;
  final RegExpMatch? m = _dfLine.firstMatch(lines[1].trim());
  if (m == null) return null;
  final int? kb = int.tryParse(m.group(4)!);
  return kb == null ? null : kb * 1024;
}

/// Free bytes on the volume of [path], or null when `df` is missing, fails or
/// gives an answer that cannot be read (for example on some FUSE mounts).
Future<int?> freeBytesViaDf(String path, {DfRunner? run}) async {
  try {
    final ProcessResult r = await (run ?? _runDf)(path);
    if (r.exitCode != 0) return null;
    return parseDfAvailableBytes(r.stdout.toString());
  } on ProcessException {
    return null;
  } on TimeoutException {
    return null;
  }
}
