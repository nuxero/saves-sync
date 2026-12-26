/// Folder chooser for Linux (spec `folder-access`, design 3.2).
library;

import 'dart:io';

import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:path/path.dart' as p;

import '../platform/folder_access.dart';
import '../platform/folder_picker.dart';
import '../platform/storage_common.dart';
import '../platform/storage_exception.dart';

class LinuxFolderPicker implements FolderPicker {
  /// [selector], [home] and [isFlatpak] exist for tests.
  LinuxFolderPicker(
    this._access, {
    this.selector,
    String? home,
    bool? isFlatpak,
  }) : _home = home ?? Platform.environment['HOME'],
       _isFlatpak = isFlatpak ?? File('/.flatpak-info').existsSync();

  final FolderAccess _access;
  final FileSelectorPlatform? selector;
  final String? _home;
  final bool _isFlatpak;

  @override
  bool get supportsTypedPath => true;

  @override
  Future<FolderRef?> pickFolder({FolderRef? initial}) async {
    final String? path = await (selector ?? FileSelectorPlatform.instance)
        .getDirectoryPathWithOptions(
          FileDialogOptions(
            initialDirectory: initial?.locator,
            confirmButtonText: 'Choose',
            canCreateDirectories: true,
          ),
        );
    if (path == null || path.isEmpty) return null;
    return _check(FolderRef(p.normalize(path)));
  }

  @override
  Future<FolderRef> fromTypedPath(String text) async {
    String t = text.trim();
    if (t.isEmpty) {
      throw const StorageNotFound('Type the path of a folder.');
    }
    final String? home = _home;
    if (t == '~') {
      t = home ?? t;
    } else if (t.startsWith('~/') && home != null) {
      t = p.join(home, t.substring(2));
    } else if (!p.isAbsolute(t) && home != null) {
      t = p.join(home, t);
    }
    if (!p.isAbsolute(t) || t.contains('\u0000')) {
      throw const StorageNotFound('Type the full path, starting with "/".');
    }
    return _check(FolderRef(p.normalize(t)), typed: true);
  }

  Future<FolderRef> _check(FolderRef ref, {bool typed = false}) async {
    try {
      await _access.stat(ref, RelPath.root);
    } on StorageAccessLost catch (e) {
      if (typed && e.reason == AccessLostReason.unavailable) {
        throw StorageNotFound(
          _isFlatpak
              ? 'No folder at that path, or the sandbox cannot see it. '
                    'Use "Choose folder" instead.'
              : 'No folder at that path.',
          cause: e,
        );
      }
      rethrow;
    }
    return ref;
  }

  @override
  Future<void> release(FolderRef ref) async {}
}
