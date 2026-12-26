import 'dart:io';

/// Forwards connections and cuts the first [cuts] of them after
/// [bytesBeforeCut] bytes, like Wi-Fi that drops in the middle of a copy.
/// From connection [deadAfter] on, nothing gets through.
class FlakyProxy {
  FlakyProxy(this._server, this.cuts, this.bytesBeforeCut);

  static Future<FlakyProxy> start(int target, int cuts, int bytes) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final proxy = FlakyProxy(server, cuts, bytes);
    server.listen((client) async {
      final upstream = await Socket.connect('127.0.0.1', target);
      proxy.connections++;
      if (proxy.connections > proxy.deadAfter) {
        client.destroy();
        upstream.destroy();
        return;
      }
      final cut = proxy.connections <= proxy.cuts;
      var sent = 0;
      void end() {
        client.destroy();
        upstream.destroy();
      }

      client.done.ignore();
      upstream.done.ignore();
      client.listen(
        (data) {
          sent += data.length;
          if (cut && sent > proxy.bytesBeforeCut) return end();
          upstream.add(data);
        },
        onDone: end,
        onError: (_) => end(),
      );
      upstream.listen(
        (data) {
          sent += data.length;
          proxy.fromTarget += data.length;
          if (cut && sent > proxy.bytesBeforeCut) return end();
          client.add(data);
        },
        onDone: end,
        onError: (_) => end(),
      );
    });
    return proxy;
  }

  final ServerSocket _server;
  final int cuts;
  final int bytesBeforeCut;
  int connections = 0;
  int fromTarget = 0;
  int deadAfter = 1 << 30;
  int get port => _server.port;
  Future<void> stop() => _server.close();
}
