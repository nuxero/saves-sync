import 'dart:async';
import 'dart:io';

/// A TCP proxy on loopback that cuts connections after a number of bytes
/// (spec `webdav-compat`, design 8, D8).
///
/// Bytes are piped unchanged, so TLS passes through and every trust mode
/// works. Each accepted connection gets its own connection to the target.
/// A cut destroys both sockets once the armed direction has carried more
/// than the given number of bytes on one connection.
final class CuttingProxy {
  CuttingProxy._(this._server, this._host, this._port) {
    _server.listen(_accept);
  }

  /// Listens on 127.0.0.1 ([listenPort] 0 picks a free port) and forwards
  /// to [host]:[port].
  static Future<CuttingProxy> start(
    String host,
    int port, {
    int listenPort = 0,
  }) async => CuttingProxy._(
    await ServerSocket.bind(InternetAddress.loopbackIPv4, listenPort),
    host,
    port,
  );

  final ServerSocket _server;
  final String _host;
  final int _port;
  final Set<Socket> _open = <Socket>{};
  int? _upLimit;
  int? _downLimit;

  /// Connections cut because they reached the armed byte limit. Socket
  /// errors and normal closes are not counted.
  int cuts = 0;

  int get port => _server.port;

  /// Cut after [bytes] from the client to the server, on each connection.
  void cutUpstreamAfter(int bytes) => _upLimit = bytes;

  /// Cut after [bytes] from the server to the client, on each connection.
  void cutDownstreamAfter(int bytes) => _downLimit = bytes;

  void clear() {
    _upLimit = null;
    _downLimit = null;
  }

  Future<void> close() async {
    for (final Socket s in _open.toList()) {
      s.destroy();
    }
    await _server.close();
  }

  Future<void> _accept(Socket client) async {
    _open.add(client);
    final Socket upstream;
    try {
      upstream = await Socket.connect(_host, _port);
    } catch (_) {
      client.destroy();
      _open.remove(client);
      return;
    }
    _open.add(upstream);
    bool cut = false;
    void kill() {
      client.destroy();
      upstream.destroy();
      _open
        ..remove(client)
        ..remove(upstream);
    }

    void pipe(Socket from, Socket to, int? Function() limit) {
      int count = 0;
      late final StreamSubscription<List<int>> sub;
      sub = from.listen(
        (List<int> data) {
          final int? max = limit();
          if (max != null && count + data.length > max) {
            final int keep = max - count;
            if (keep > 0) to.add(data.sublist(0, keep));
            count = max;
            if (!cut) {
              cut = true;
              cuts++;
            }
            // Let the kept bytes reach the socket before the cut.
            to.flush().whenComplete(kill).ignore();
            sub.cancel();
            return;
          }
          count += data.length;
          to.add(data);
          // Back-pressure: wait until the other side took the bytes.
          sub.pause(to.flush().catchError((Object _) {}));
        },
        onDone: () {
          try {
            to.close().ignore();
          } catch (_) {
            // A flush is still pending; the socket closes with its peer.
          }
        },
        onError: (Object _) => kill(),
        cancelOnError: true,
      );
    }

    pipe(client, upstream, () => _upLimit);
    pipe(upstream, client, () => _downLimit);
  }
}
