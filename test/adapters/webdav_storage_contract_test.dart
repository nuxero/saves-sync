import 'package:flutter_test/flutter_test.dart';

import '../fakes/remote_storage_contract.dart';
import '../fakes/webdav_harness.dart';

void main() {
  late DavHarness h;
  setUpAll(() async => h = await DavHarness.start());
  tearDownAll(() => h.close());

  remoteStorageContract(() => h.make());
}
