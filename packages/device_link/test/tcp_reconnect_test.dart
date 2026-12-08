import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:device_link/device_link.dart';
import 'package:mesh_protocol/mesh_protocol.dart';
import 'package:test/test.dart';

/// TCP companion auto-reconnect after an unexpected socket loss.
///
/// A suspended laptop, a WiFi reassociation or a companion reboot all look
/// the same from the link: the socket dies on its own. The link must redial
/// on its own; an intentional [TcpDeviceLink.disconnect] — including the one
/// a reply timeout takes — must never resurrect the link.
void main() {
  late _DeviceInfoServer device;
  late TcpDeviceLink link;

  tearDown(() async {
    await link.disconnect();
    await device.close();
  });

  Future<TcpDeviceLink> newLink({
    int reconnectDelayMs = 5,
    bool autoReconnect = true,
    Duration requestTimeout = const Duration(seconds: 2),
    TcpSocketConnector? socketConnector,
  }) async {
    link = TcpDeviceLink(
      host: '127.0.0.1',
      port: device.port,
      requestTimeout: requestTimeout,
      reconnectDelay: Duration(milliseconds: reconnectDelayMs),
      autoReconnect: autoReconnect,
      socketConnector: socketConnector ??
          (host, port, timeout) => Socket.connect(host, port, timeout: timeout),
    );
    await link.connect();
    return link;
  }

  test('a peer that drops the socket is redialed and the link works again',
      () async {
    device = await _DeviceInfoServer.start();
    await newLink();
    expect(link.currentState, LinkState.connected);

    // Subscribe before the drop so no transition is missed.
    final dropped =
        link.state.firstWhere((state) => state == LinkState.disconnected);
    final reconnected =
        link.state.firstWhere((state) => state == LinkState.connected);

    await device.dropSockets();
    await dropped;
    await reconnected;

    final info = await link.deviceInfo();
    expect(info.firmwareVerCode, 14);
  });

  test('failed reconnect attempts back off and retry until the peer returns',
      () async {
    device = await _DeviceInfoServer.start();
    var attempts = 0;
    var failuresLeft = 0;
    await newLink(socketConnector: (host, port, timeout) async {
      attempts++;
      if (failuresLeft > 0) {
        failuresLeft--;
        throw const SocketException('peer down');
      }
      return Socket.connect(host, port, timeout: timeout);
    });
    expect(link.currentState, LinkState.connected);
    failuresLeft = 3; // the next three redials fail, the fourth succeeds

    final dropped =
        link.state.firstWhere((state) => state == LinkState.disconnected);
    final reconnected =
        link.state.firstWhere((state) => state == LinkState.connected);

    await device.dropSockets();
    await dropped;
    await reconnected;

    // Initial connect, three failed redials (each backing off), one success.
    expect(attempts, 5);
    final info = await link.deviceInfo();
    expect(info.firmwareVerCode, 14);
  });

  test('an intentional disconnect never reconnects', () async {
    device = await _DeviceInfoServer.start();
    var attempts = 0;
    await newLink(socketConnector: (host, port, timeout) async {
      attempts++;
      return Socket.connect(host, port, timeout: timeout);
    });
    expect(link.currentState, LinkState.connected);

    await link.disconnect();
    // Well past the reconnect delay: a reconnect loop would have dialed again.
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(link.currentState, LinkState.disconnected);
    expect(attempts, 1);
  });

  test('autoReconnect: false leaves the link dead after a loss', () async {
    device = await _DeviceInfoServer.start();
    var attempts = 0;
    await newLink(
      autoReconnect: false,
      socketConnector: (host, port, timeout) async {
        attempts++;
        return Socket.connect(host, port, timeout: timeout);
      },
    );
    final dropped =
        link.state.firstWhere((state) => state == LinkState.disconnected);

    await device.dropSockets();
    await dropped;
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(link.currentState, LinkState.disconnected);
    expect(attempts, 1);
    await expectLater(
      link.deviceInfo(),
      throwsA(isA<DeviceCommandError>()
          .having((e) => e.kind, 'kind', DeviceCommandErrorKind.disconnected)),
    );
  });

  test('a reply timeout disconnects on purpose and does not reconnect',
      () async {
    device = await _DeviceInfoServer.start(answer: false);
    var attempts = 0;
    await newLink(
      requestTimeout: const Duration(milliseconds: 20),
      socketConnector: (host, port, timeout) async {
        attempts++;
        return Socket.connect(host, port, timeout: timeout);
      },
    );

    await expectLater(link.deviceInfo(), throwsA(isA<DeviceCommandError>()));
    // Well past the reconnect delay: the timeout path is an intentional
    // disconnect (the device is present but silent), so no redial happens.
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(link.currentState, LinkState.disconnected);
    expect(attempts, 1);
  });
}

/// A minimal companion that answers every received frame with a canned
/// DEVICE_INFO reply. With [answer] false it stays silent.
class _DeviceInfoServer {
  _DeviceInfoServer._(this._server, this._answer) {
    _server.listen(_accept);
  }

  final ServerSocket _server;
  final bool _answer;
  final List<Socket> _sockets = [];

  int get port => _server.port;

  static Future<_DeviceInfoServer> start({bool answer = true}) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    return _DeviceInfoServer._(server, answer);
  }

  // [respCodeDeviceInfo, fw=14, maxContacts/2=32, maxChannels=4].
  static final Uint8List _infoPayload =
      Uint8List.fromList([respCodeDeviceInfo, 14, 32, 4]);

  void _accept(Socket socket) {
    _sockets.add(socket);
    socket.listen((data) {
      if (!_answer || data.isEmpty) return;
      socket.add(<int>[
        frameOutboundPrefix,
        _infoPayload.length & 0xFF,
        (_infoPayload.length >> 8) & 0xFF,
        ..._infoPayload,
      ]);
    }, onError: (_) {});
  }

  Future<void> dropSockets() async {
    for (final socket in _sockets) {
      socket.destroy();
    }
    _sockets.clear();
  }

  Future<void> close() async {
    await dropSockets();
    await _server.close();
  }
}
