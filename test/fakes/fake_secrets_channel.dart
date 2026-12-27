import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/adapters/android_secret_store.dart';

/// Plays the Kotlin side of the secrets channel in memory, with the same
/// protocol and error codes (design 8).
class FakeSecretsChannel {
  FakeSecretsChannel() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, _handle);
  }

  final MethodChannel channel = const MethodChannel(secretsChannelName);
  final Map<String, String> data = <String, String>{};
  final Set<String> unreadable = <String>{};
  final List<MethodCall> calls = <MethodCall>[];

  /// When set, every call fails with this PlatformException.
  PlatformException? failWith;

  void dispose() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  }

  Future<Object?> _handle(MethodCall c) async {
    calls.add(c);
    if (failWith != null) throw failWith!;
    final Map<Object?, Object?> a = c.arguments as Map<Object?, Object?>;
    final String id = a['id']! as String;
    switch (c.method) {
      case 'read':
        if (unreadable.contains(id)) {
          throw PlatformException(code: 'unreadable', message: 'text $id');
        }
        return data[id];
      case 'write':
        unreadable.remove(id);
        data[id] = a['password']! as String;
        return null;
      case 'delete':
        data.remove(id);
        unreadable.remove(id);
        return null;
    }
    throw MissingPluginException();
  }
}
