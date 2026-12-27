import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/platform/folder_access.dart';

import '../fakes/fake_folder_access.dart';
import '../fakes/folder_access_contract.dart';

void main() {
  group('FakeFolderAccess follows the FolderAccess contract', () {
    folderAccessContract(
      () async => (FakeFolderAccess(), const FolderRef('/fake')),
    );
  });
}
