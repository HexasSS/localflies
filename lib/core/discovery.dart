import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'models.dart';

final _group = InternetAddress('239.255.76.70');
const _maxDatagram = 1024;

/// A phone that answered on the network. Nothing here is trusted: [id] only
/// says which certificate to expect, and the TLS connection checks it.
class FoundPhone {
  const FoundPhone(this.id, this.name, this.host, this.port);

  final String id;
  final String name;
  final String host;
  final int port;
}

Map<String, dynamic>? _decode(Datagram? datagram) {
  if (datagram == null || datagram.data.length > _maxDatagram) return null;
  try {
    final json = jsonDecode(utf8.decode(datagram.data));
    if (json is Map<String, dynamic> &&
        json['app'] == 'localfiles' &&
        json['v'] == protocolVersion) {
      return json;
    }
  } on FormatException {
    // Not ours.
  }
  return null;
}

/// Runs on the phone and answers PCs that are looking for it.
class DiscoveryResponder {
  RawDatagramSocket? _socket;

  Future<void> start({
    required String id,
    required String name,
    required int port,
    int listenPort = discoveryPort,
  }) async {
    final socket = await RawDatagramSocket.bind(
      InternetAddress.anyIPv4,
      listenPort,
    );
    _socket = socket;
    for (final interface in await NetworkInterface.list(
      type: InternetAddressType.IPv4,
    )) {
      try {
        socket.joinMulticast(_group, interface);
      } on OSError {
        // Some interfaces (mobile data) have no multicast.
      } on SocketException {
        // Same.
      }
    }
    final reply = utf8.encode(
      jsonEncode({
        'app': 'localfiles',
        'v': protocolVersion,
        'type': 'phone',
        'id': id,
        'name': name,
        'port': port,
      }),
    );
    socket.listen((event) {
      if (event != RawSocketEvent.read) return;
      final datagram = socket.receive();
      if (_decode(datagram)?['type'] == 'find') {
        socket.send(reply, datagram!.address, datagram.port);
      }
    }, onError: (Object _) {});
  }

  void stop() {
    _socket?.close();
    _socket = null;
  }
}

/// Runs on the PC. Asks every network interface for phones for [duration].
Future<List<FoundPhone>> findPhones({
  Duration duration = const Duration(seconds: 2),
  int port = discoveryPort,
}) async {
  final found = <String, FoundPhone>{};
  final sockets = <RawDatagramSocket>[];
  final question = utf8.encode(
    jsonEncode({'app': 'localfiles', 'v': protocolVersion, 'type': 'find'}),
  );
  final interfaces = await NetworkInterface.list(
    type: InternetAddressType.IPv4,
    includeLoopback: true,
  );
  for (final address in interfaces.expand((i) => i.addresses)) {
    try {
      final socket = await RawDatagramSocket.bind(address, 0);
      socket.broadcastEnabled = true;
      socket.listen((event) {
        if (event != RawSocketEvent.read) return;
        final datagram = socket.receive();
        final json = _decode(datagram);
        if (json
            case {
              'type': 'phone',
              'id': final String id,
              'name': final String name,
              'port': final int port,
            }
            when port > 0 && port < 65536) {
          found[id] = FoundPhone(id, name, datagram!.address.address, port);
        }
      }, onError: (Object _) {});
      sockets.add(socket);
    } on SocketException {
      // This interface cannot send. Try the others.
    }
  }
  try {
    for (var round = 0; round < 3; round++) {
      for (final socket in sockets) {
        final targets = [_group, InternetAddress('255.255.255.255')];
        if (socket.address.isLoopback) {
          targets
            ..clear()
            ..add(InternetAddress.loopbackIPv4);
        }
        for (final target in targets) {
          try {
            socket.send(question, target, port);
          } on SocketException {
            // Network unreachable on this interface.
          }
        }
      }
      await Future<void>.delayed(duration ~/ 3);
    }
  } finally {
    for (final socket in sockets) {
      socket.close();
    }
  }
  return found.values.toList();
}
