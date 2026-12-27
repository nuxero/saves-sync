/// Folder chooser for Android: the system picker with a persisted grant
/// (spec `folder-access`, design 5.3).
library;

import 'dart:async';

import 'package:flutter/services.dart';

import '../platform/folder_access.dart';
import '../platform/folder_picker.dart';
import 'android_folder_access.dart';

class AndroidFolderPicker implements FolderPicker {
  AndroidFolderPicker({MethodChannel? channel, Duration? timeout})
    : _channel = channel ?? const MethodChannel(safChannelName),
      _timeout = timeout ?? const Duration(minutes: 10);

  final MethodChannel _channel;
  final Duration _timeout;

  @override
  bool get supportsTypedPath => false;

  @override
  Future<FolderRef?> pickFolder({FolderRef? initial}) async {
    try {
      final Future<String?> pick = _channel.invokeMethod<String>(
        'pickFolder',
        <String, Object?>{'initial': initial?.locator},
      );
      // After the timeout, ask the native side to give up. It answers the
      // pick with null, and a selection that arrives later is dropped without
      // taking a grant. A selection that is already being saved still arrives
      // here, so a granted folder is never lost.
      final String? uri = await pick.timeout(
        _timeout,
        onTimeout: () async {
          try {
            await _channel.invokeMethod<void>('cancelPick');
          } on PlatformException {
            // The pick answers on its own.
          } on MissingPluginException {
            return null;
          }
          return pick;
        },
      );
      return uri == null ? null : FolderRef(uri);
    } on PlatformException catch (e) {
      throw mapSafError(e);
    }
  }

  @override
  Future<FolderRef> fromTypedPath(String text) =>
      throw UnsupportedError('Android folders are chosen with the picker.');

  @override
  Future<void> release(FolderRef ref) async {
    try {
      await _channel.invokeMethod<void>('releaseFolder', <String, Object?>{
        'root': ref.locator,
      });
    } on PlatformException catch (e) {
      throw mapSafError(e);
    }
  }
}
