/// Builds a [RemoteStorage] from a saved remote (spec `snapshot-listing`,
/// SL2 and design 4.1). Only `main.dart` and tests import this file.
library;

import 'dart:io';

import '../domain/models/remote.dart' as model;
import '../domain/operation_log.dart';
import '../platform/folder_access.dart';
import '../platform/remote_opener.dart';
import '../platform/remote_storage.dart';
import '../platform/secret_store.dart';
import 'storage_folder_remote.dart';
import 'webdav_services.dart';
import 'webdav_storage.dart';

final class AppRemoteOpener implements RemoteOpener {
  AppRemoteOpener({
    required this._folders,
    required this._secrets,
    required this._log,
    this._clientFactory,
  });

  final FolderAccess _folders;
  final SecretStore _secrets;
  final OperationLog _log;
  final HttpClient Function()? _clientFactory;

  @override
  RemoteHandle open(model.Remote remote) => switch (remote) {
    model.StorageFolderRemote r => _Handle(
      StorageFolderRemote(_folders, FolderRef(r.folder)),
      () {},
    ),
    model.WebDavRemote r => _webDav(r),
  };

  RemoteHandle _webDav(model.WebDavRemote remote) {
    final WebDavStorage storage = createWebDavStorage(
      remote,
      secrets: _secrets,
      log: _log,
      clientFactory: _clientFactory,
    );
    return _Handle(storage, storage.close);
  }
}

final class _Handle implements RemoteHandle {
  _Handle(this.storage, this._onClose);

  @override
  final RemoteStorage storage;
  final void Function() _onClose;
  bool _closed = false;

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _onClose();
  }
}
