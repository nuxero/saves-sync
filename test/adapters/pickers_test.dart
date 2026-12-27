import 'dart:async';
import 'dart:io';

import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:save_sync/adapters/android_folder_access.dart';
import 'package:save_sync/adapters/android_folder_picker.dart';
import 'package:save_sync/adapters/linux_folder_picker.dart';
import 'package:save_sync/adapters/local_folder_access.dart';
import 'package:save_sync/platform/folder_access.dart';
import 'package:save_sync/platform/storage_exception.dart';

class _FakeSelector extends FileSelectorPlatform {
  String? answer;
  FileDialogOptions? seen;
  @override
  Future<String?> getDirectoryPathWithOptions(FileDialogOptions options) async {
    seen = options;
    return answer;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('LinuxFolderPicker', () {
    late Directory home;
    late _FakeSelector sel;
    setUp(() {
      home = Directory.systemTemp.createTempSync('home_');
      Directory(p.join(home.path, 'Saves')).createSync();
      File(p.join(home.path, 'a.txt')).writeAsStringSync('x');
      sel = _FakeSelector();
    });
    tearDown(() => home.deleteSync(recursive: true));

    LinuxFolderPicker make({bool flatpak = false}) => LinuxFolderPicker(
      LocalFolderAccess(),
      selector: sel,
      home: home.path,
      isFlatpak: flatpak,
    );

    test('supports typed paths and release does nothing', () async {
      final LinuxFolderPicker pk = make();
      expect(pk.supportsTypedPath, isTrue);
      await pk.release(const FolderRef('/anything'));
    });

    test('pickFolder returns the chosen folder, normalized', () async {
      sel.answer = '${home.path}/Saves/';
      final FolderRef? r = await make().pickFolder(
        initial: FolderRef(home.path),
      );
      expect(r, FolderRef(p.join(home.path, 'Saves')));
      expect(sel.seen!.initialDirectory, home.path);
      expect(sel.seen!.canCreateDirectories, isTrue);
    });

    test('pickFolder returns null when the user cancels', () async {
      sel.answer = null;
      expect(await make().pickFolder(), isNull);
      sel.answer = '';
      expect(await make().pickFolder(), isNull);
    });

    test('pickFolder refuses a path it cannot open', () async {
      sel.answer = p.join(home.path, 'missing');
      await expectLater(make().pickFolder(), throwsA(isA<StorageAccessLost>()));
    });

    test('typed: absolute path', () async {
      expect(
        await make().fromTypedPath('  ${home.path}/Saves  '),
        FolderRef(p.join(home.path, 'Saves')),
      );
    });
    test('typed: ~ and ~/x', () async {
      expect(await make().fromTypedPath('~'), FolderRef(home.path));
      expect(
        await make().fromTypedPath('~/Saves'),
        FolderRef(p.join(home.path, 'Saves')),
      );
    });
    test('typed: relative paths are relative to the home folder', () async {
      expect(
        await make().fromTypedPath('Saves'),
        FolderRef(p.join(home.path, 'Saves')),
      );
    });
    test('typed: dots and trailing slashes are cleaned', () async {
      expect(
        await make().fromTypedPath('${home.path}/Saves/../Saves/./'),
        FolderRef(p.join(home.path, 'Saves')),
      );
    });
    test('typed: empty text', () async {
      await expectLater(
        make().fromTypedPath('   '),
        throwsA(isA<StorageNotFound>()),
      );
    });
    test('typed: a missing folder is StorageNotFound with advice', () async {
      await expectLater(
        make().fromTypedPath('${home.path}/nope'),
        throwsA(
          isA<StorageNotFound>().having(
            (e) => e.message,
            'message',
            'No folder at that path.',
          ),
        ),
      );
    });
    test('typed: in Flatpak the message points to the chooser', () async {
      await expectLater(
        make(flatpak: true).fromTypedPath('${home.path}/nope'),
        throwsA(
          isA<StorageNotFound>().having(
            (e) => e.message,
            'message',
            contains('Choose folder'),
          ),
        ),
      );
    });
    test('typed: a file is not a folder', () async {
      await expectLater(
        make().fromTypedPath('${home.path}/a.txt'),
        throwsA(isA<StorageNotFound>()),
      );
    });
    test('typed: messages do not repeat the path', () async {
      try {
        await make().fromTypedPath('${home.path}/nope');
        fail('should throw');
      } on StorageException catch (e) {
        expect(e.message, isNot(contains(home.path)));
      }
    });
  });

  group('AndroidFolderPicker', () {
    const MethodChannel ch = MethodChannel(safChannelName);
    final List<MethodCall> calls = <MethodCall>[];
    Object? Function(MethodCall)? handler;

    setUp(() {
      calls.clear();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(ch, (MethodCall c) async {
            calls.add(c);
            return handler!(c);
          });
    });
    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(ch, null);
    });

    test('typed paths are not supported', () {
      final AndroidFolderPicker pk = AndroidFolderPicker();
      expect(pk.supportsTypedPath, isFalse);
      expect(() => pk.fromTypedPath('/x'), throwsUnsupportedError);
    });

    test('pickFolder returns the tree URI', () async {
      handler = (c) => 'content://x/tree/y';
      final FolderRef? r = await AndroidFolderPicker().pickFolder(
        initial: const FolderRef('content://x/tree/start'),
      );
      expect(r, const FolderRef('content://x/tree/y'));
      expect(calls.single.method, 'pickFolder');
      expect(
        (calls.single.arguments as Map)['initial'],
        'content://x/tree/start',
      );
    });

    test('pickFolder returns null on cancel', () async {
      handler = (c) => null;
      expect(await AndroidFolderPicker().pickFolder(), isNull);
    });

    test('pickFolder maps a lost grant', () async {
      handler = (c) => throw PlatformException(
        code: 'access_lost_permission',
        message: 'Android did not keep access.',
      );
      await expectLater(
        AndroidFolderPicker().pickFolder(),
        throwsA(
          isA<StorageAccessLost>().having(
            (e) => e.reason,
            'reason',
            AccessLostReason.permission,
          ),
        ),
      );
    });

    test(
      'pickFolder gives up after the timeout and cancels the native pick',
      () async {
        // Like the plugin: cancelPick answers the open pick with null.
        final Completer<String?> open = Completer<String?>();
        handler = (c) {
          if (c.method == 'pickFolder') return open.future;
          if (!open.isCompleted) open.complete(null);
          return null;
        };
        expect(
          await AndroidFolderPicker(timeout: const Duration(milliseconds: 50))
              .pickFolder(),
          isNull,
        );
        expect(calls.map((c) => c.method), <String>[
          'pickFolder',
          'cancelPick',
        ]);
      },
    );

    test('a folder saved while the timeout fires is still returned', () async {
      // The native side was already persisting the grant: cancelPick finds no
      // open pick, and the pick answers with the URI.
      final Completer<String?> open = Completer<String?>();
      handler = (c) {
        if (c.method == 'pickFolder') return open.future;
        Future<void>.delayed(
          const Duration(milliseconds: 10),
          () => open.complete('content://x/tree/late'),
        );
        return null;
      };
      expect(
        await AndroidFolderPicker(timeout: const Duration(milliseconds: 50))
            .pickFolder(),
        const FolderRef('content://x/tree/late'),
      );
    });

    test('release sends the URI', () async {
      handler = (c) => null;
      await AndroidFolderPicker().release(
        const FolderRef('content://x/tree/y'),
      );
      expect(calls.single.method, 'releaseFolder');
      expect((calls.single.arguments as Map)['root'], 'content://x/tree/y');
    });
  });
}
