/// Chooses the folder access implementation for the running OS (design 9).
library;

import 'dart:io';

import '../platform/folder_access.dart';
import '../platform/folder_picker.dart';
import 'android_folder_access.dart';
import 'android_folder_picker.dart';
import 'linux_folder_picker.dart';
import 'local_folder_access.dart';

final class FolderServices {
  final FolderAccess access;
  final FolderPicker picker;
  const FolderServices(this.access, this.picker);
}

FolderServices createFolderServices() {
  if (Platform.isAndroid) {
    return FolderServices(AndroidFolderAccess(), AndroidFolderPicker());
  }
  final LocalFolderAccess access = LocalFolderAccess();
  return FolderServices(access, LinuxFolderPicker(access));
}
