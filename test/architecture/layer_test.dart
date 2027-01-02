import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Layer rule: domain <- data, platform <- ui <- main.
///
/// - domain: no other layer, no dart:io, no Flutter.
/// - platform: domain only, no dart:io, no Flutter.
/// - data: domain only (may use dart:io and plain packages), no Flutter.
/// - adapters: domain and platform (may use dart:io and Flutter). Implements
///   the platform interfaces. Only main.dart and tests import it.
/// - engine: domain, platform and engine; pure Dart, no dart:io, no Flutter.
///   Only ui (and main.dart) may import it.
/// - ui and main.dart: anything.
const Map<String, Set<String>> _allowedLayers = {
  'domain': {'domain'},
  'platform': {'domain', 'platform'},
  'data': {'domain', 'data'},
  'adapters': {'domain', 'platform', 'adapters'},
  'engine': {'domain', 'platform', 'engine'},
  'ui': {'domain', 'data', 'platform', 'engine', 'ui'},
};

const Set<String> _pureLayers = {'domain', 'platform', 'engine'};
const Set<String> _noFlutterLayers = {'domain', 'platform', 'data', 'engine'};

final RegExp _folderAccessWord = RegExp(r'\bFolderAccess\b');

final RegExp _importLine = RegExp(
  r'''^\s*(?:import|export)\s+['"]([^'"]+)['"]''',
  multiLine: true,
);

String? _layerOf(String path) {
  final parts = path.split('/');
  if (parts.length < 3 || parts[0] != 'lib') return null; // lib/main.dart
  return parts[1];
}

String _resolve(String fromFile, String target) {
  final base = fromFile.split('/')..removeLast();
  for (final seg in target.split('/')) {
    if (seg == '..') {
      base.removeLast();
    } else if (seg != '.') {
      base.add(seg);
    }
  }
  return base.join('/');
}

/// Returns one message per violation. [sources] maps `lib/...` paths to text.
List<String> findViolations(Map<String, String> sources) {
  final out = <String>[];
  for (final entry in sources.entries) {
    final layer = _layerOf(entry.key);
    if (layer == null) continue;
    final allowed = _allowedLayers[layer];
    if (allowed == null) {
      out.add('${entry.key}: unknown layer "$layer"');
      continue;
    }
    // Spec `push`, PU1.5: engine code reads folders through `FolderReader`
    // only, so it cannot write to a target folder (R4.10).
    if (layer == 'engine') {
      final code = entry.value
          .split('\n')
          .where((l) => !l.trimLeft().startsWith('//'))
          .join('\n');
      if (_folderAccessWord.hasMatch(code)) {
        out.add('${entry.key}: engine must use FolderReader, not FolderAccess');
      }
    }
    for (final m in _importLine.allMatches(entry.value)) {
      final target = m.group(1)!;
      String? targetLayer;
      if (target.startsWith('package:save_sync/')) {
        targetLayer = _layerOf(
          'lib/${target.substring('package:save_sync/'.length)}',
        );
        if (targetLayer == null) {
          out.add('${entry.key}: imports the app entry point ($target)');
          continue;
        }
      } else if (!target.contains(':')) {
        targetLayer = _layerOf(_resolve(entry.key, target));
        if (targetLayer == null) {
          out.add('${entry.key}: imports outside the layers ($target)');
          continue;
        }
      }
      if (targetLayer != null && !allowed.contains(targetLayer)) {
        out.add('${entry.key}: $layer must not import $targetLayer ($target)');
      }
      if (_pureLayers.contains(layer) &&
          (target == 'dart:io' || target == 'dart:ui')) {
        out.add('${entry.key}: $layer must not import $target');
      }
      if (_noFlutterLayers.contains(layer) &&
          (target.startsWith('package:flutter/') ||
              target.startsWith('package:flutter_') ||
              target.startsWith('package:material_ui/') ||
              target == 'dart:ui')) {
        out.add('${entry.key}: $layer must not import Flutter ($target)');
      }
    }
  }
  return out;
}

void main() {
  test('the real source tree follows the layer rule', () {
    final sources = <String, String>{};
    for (final f in Directory(
      'lib',
    ).listSync(recursive: true).whereType<File>()) {
      if (f.path.endsWith('.dart')) {
        sources[f.path.replaceAll('\\', '/')] = f.readAsStringSync();
      }
    }
    expect(sources, isNotEmpty);
    expect(findViolations(sources), isEmpty);
  });

  group('checker detects violations (self-test)', () {
    final cases = <(String, String, String, bool)>[
      (
        'domain imports data (relative)',
        'lib/domain/a.dart',
        "import '../data/b.dart';",
        true,
      ),
      (
        'domain imports ui (package)',
        'lib/domain/a.dart',
        "import 'package:save_sync/ui/app.dart';",
        true,
      ),
      (
        'domain imports dart:io',
        'lib/domain/a.dart',
        "import 'dart:io';",
        true,
      ),
      (
        'domain imports flutter',
        'lib/domain/a.dart',
        "import 'package:flutter/material.dart';",
        true,
      ),
      (
        'domain imports material_ui',
        'lib/domain/a.dart',
        "import 'package:material_ui/material_ui.dart';",
        true,
      ),
      (
        'domain exports data',
        'lib/domain/a.dart',
        "export '../data/b.dart';",
        true,
      ),
      (
        'domain imports main',
        'lib/domain/a.dart',
        "import 'package:save_sync/main.dart';",
        true,
      ),
      (
        'domain imports itself',
        'lib/domain/rules/a.dart',
        "import '../models/b.dart';",
        false,
      ),
      (
        'domain imports meta and dart:async',
        'lib/domain/a.dart',
        "import 'dart:async';\nimport 'package:meta/meta.dart';",
        false,
      ),
      (
        'platform imports domain',
        'lib/platform/a.dart',
        "import '../domain/b.dart';",
        false,
      ),
      (
        'platform imports data',
        'lib/platform/a.dart',
        "import '../data/b.dart';",
        true,
      ),
      (
        'platform imports dart:io',
        'lib/platform/a.dart',
        "import 'dart:io';",
        true,
      ),
      (
        'data imports domain',
        'lib/data/a.dart',
        "import '../domain/b.dart';",
        false,
      ),
      (
        'data imports platform',
        'lib/data/a.dart',
        "import '../platform/b.dart';",
        true,
      ),
      ('data imports ui', 'lib/data/a.dart', "import '../ui/b.dart';", true),
      ('data imports dart:io', 'lib/data/a.dart', "import 'dart:io';", false),
      (
        'data imports flutter',
        'lib/data/a.dart',
        "import 'package:flutter/foundation.dart';",
        true,
      ),
      (
        'ui imports everything',
        'lib/ui/a.dart',
        "import '../data/b.dart';\nimport '../platform/c.dart';\nimport '../domain/d.dart';",
        false,
      ),
      (
        'main may import anything',
        'lib/main.dart',
        "import 'ui/app.dart';\nimport 'data/x.dart';",
        false,
      ),
      (
        'adapters imports platform, domain, dart:io and flutter',
        'lib/adapters/a.dart',
        "import '../platform/b.dart';\nimport '../domain/c.dart';\nimport 'dart:io';\nimport 'package:flutter/services.dart';",
        false,
      ),
      (
        'adapters imports data',
        'lib/adapters/a.dart',
        "import '../data/b.dart';",
        true,
      ),
      (
        'adapters imports ui',
        'lib/adapters/a.dart',
        "import '../ui/b.dart';",
        true,
      ),
      (
        'ui imports adapters',
        'lib/ui/a.dart',
        "import '../adapters/b.dart';",
        true,
      ),
      (
        'platform imports adapters',
        'lib/platform/a.dart',
        "import '../adapters/b.dart';",
        true,
      ),
      (
        'domain imports adapters (package)',
        'lib/domain/a.dart',
        "import 'package:save_sync/adapters/b.dart';",
        true,
      ),
      (
        'engine imports domain, platform and engine',
        'lib/engine/a.dart',
        "import '../domain/b.dart';\nimport '../platform/c.dart';\nimport 'd.dart';\nimport 'dart:async';",
        false,
      ),
      (
        'engine imports dart:io',
        'lib/engine/a.dart',
        "import 'dart:io';",
        true,
      ),
      (
        'engine imports flutter',
        'lib/engine/a.dart',
        "import 'package:flutter/foundation.dart';",
        true,
      ),
      (
        'engine imports adapters',
        'lib/engine/a.dart',
        "import '../adapters/b.dart';",
        true,
      ),
      (
        'engine imports data',
        'lib/engine/a.dart',
        "import '../data/b.dart';",
        true,
      ),
      (
        'engine imports ui',
        'lib/engine/a.dart',
        "import '../ui/b.dart';",
        true,
      ),
      (
        'adapters imports engine',
        'lib/adapters/a.dart',
        "import '../engine/b.dart';",
        true,
      ),
      (
        'domain imports engine',
        'lib/domain/a.dart',
        "import '../engine/b.dart';",
        true,
      ),
      (
        'platform imports engine',
        'lib/platform/a.dart',
        "import '../engine/b.dart';",
        true,
      ),
      (
        'data imports engine',
        'lib/data/a.dart',
        "import '../engine/b.dart';",
        true,
      ),
      (
        'ui imports engine',
        'lib/ui/a.dart',
        "import '../engine/b.dart';",
        false,
      ),
      (
        'engine names FolderAccess',
        'lib/engine/a.dart',
        'Future<void> f(FolderAccess a) async {}',
        true,
      ),
      (
        'engine names FolderAccess only in a comment',
        'lib/engine/a.dart',
        '/// Takes a FolderReader, not a FolderAccess.\nclass A {}',
        false,
      ),
      (
        'engine uses FolderReader',
        'lib/engine/a.dart',
        'Future<void> f(FolderReader a) async {}',
        false,
      ),
      (
        'ui may name FolderAccess',
        'lib/ui/a.dart',
        'Future<void> f(FolderAccess a) async {}',
        false,
      ),
      ('unknown layer', 'lib/misc/a.dart', "import 'dart:async';", true),
      (
        'relative import that escapes lib',
        'lib/domain/a.dart',
        "import '../../test/x.dart';",
        true,
      ),
    ];
    for (final (desc, path, src, shouldFail) in cases) {
      test(desc, () {
        final v = findViolations({path: src});
        expect(v.isNotEmpty, shouldFail, reason: v.join('\n'));
      });
    }
  });
}
