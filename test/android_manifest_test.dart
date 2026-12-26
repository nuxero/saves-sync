import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// R9.4: no storage permission, no "all files access". The merged manifest of a
/// build is checked on the emulator (`ManifestPermissionsTest`); this checks
/// the source manifests.
void main() {
  const Set<String> forbidden = <String>{
    'android.permission.MANAGE_EXTERNAL_STORAGE',
    'android.permission.READ_EXTERNAL_STORAGE',
    'android.permission.WRITE_EXTERNAL_STORAGE',
    'android.permission.READ_MEDIA_IMAGES',
    'android.permission.READ_MEDIA_VIDEO',
    'android.permission.READ_MEDIA_AUDIO',
    'android.permission.MANAGE_DOCUMENTS',
  };

  final RegExp permission = RegExp(
    r'<uses-permission[^>]*android:name="([^"]+)"',
  );

  Set<String> requested(String path) => permission
      .allMatches(File(path).readAsStringSync())
      .map((RegExpMatch m) => m.group(1)!)
      .toSet();

  const Map<String, String> manifests = <String, String>{
    'main': 'android/app/src/main/AndroidManifest.xml',
    'debug': 'android/app/src/debug/AndroidManifest.xml',
    'profile': 'android/app/src/profile/AndroidManifest.xml',
  };

  for (final MapEntry<String, String> e in manifests.entries) {
    test('the ${e.key} manifest asks for no storage permission', () {
      expect(requested(e.value).intersection(forbidden), isEmpty);
    });
  }

  test('the main manifest asks for no permission at all', () {
    expect(requested(manifests['main']!), isEmpty);
  });

  test(
    'the test provider and test activity are only in the debug manifest',
    () {
      for (final String name in <String>['main', 'profile']) {
        final String text = File(manifests[name]!).readAsStringSync();
        expect(text, isNot(contains('TestDocumentsProvider')), reason: name);
        expect(text, isNot(contains('PickerTestActivity')), reason: name);
        expect(text, isNot(contains('MANAGE_DOCUMENTS')), reason: name);
      }
      final String debug = File(manifests['debug']!).readAsStringSync();
      expect(debug, contains('TestDocumentsProvider'));
    },
  );

  test('the test classes are in the debug source set only', () {
    expect(
      Directory('android/app/src/main')
          .listSync(recursive: true)
          .whereType<File>()
          .where((File f) => f.path.contains('Test')),
      isEmpty,
    );
  });
}
