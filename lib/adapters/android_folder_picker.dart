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
      final String? uri = await _channel
          .invokeMethod<String>('pickFolder', <String, Object?>{
            'initial': initial?.locator,
          })
          .timeout(_timeout, onTimeout: () => null);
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
