import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:device_link/device_link.dart';
import 'package:mesh_protocol/mesh_protocol.dart';
import 'package:test/test.dart';

/// TCP companion auto-reconnect after an unexpected socket loss.
///
/// A suspended laptop, a WiFi reassociation or a companion reboot all look
/// the same from the link: the socket dies on its own, or a request times
/// out against a peer that has gone silent. The link must redial on its
/// own; only an intentional [TcpDeviceLink.disconnect] must never
/// resurrect the link.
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

  /// A link over two fake sockets in sequence: the first dial gets
  /// [first], the redial gets [second]. The real [_DeviceInfoServer] is
  /// started only for the shared tearDown.
  Future<(_FakeSocket, _FakeSocket)> newFakeLink({
    bool autoReconnect = true,
  }) async {
    device = await _DeviceInfoServer.start();
    final first = _FakeSocket();
    final second = _FakeSocket();
    final dials = [first, second];
    link = TcpDeviceLink(
      host: '127.0.0.1',
      port: device.port,
      reconnectDelay: const Duration(milliseconds: 5),
      autoReconnect: autoReconnect,
      socketConnector: (host, port, timeout) async => dials.removeAt(0),
    );
    await link.connect();
    return (first, second);
  }

  Matcher throwsDisconnected() => throwsA(isA<DeviceCommandError>()
      .having((e) => e.kind, 'kind', DeviceCommandErrorKind.disconnected));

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

  test('a reply timeout is an unexpected loss and the link redials', () async {
    device = await _DeviceInfoServer.start(answer: false);
    var attempts = 0;
    await newLink(
      requestTimeout: const Duration(milliseconds: 20),
      socketConnector: (host, port, timeout) async {
        attempts++;
        return Socket.connect(host, port, timeout: timeout);
      },
    );
    final reconnected =
        link.state.firstWhere((state) => state == LinkState.connected);

    await expectLater(link.deviceInfo(), throwsA(isA<DeviceCommandError>()));
    // The peer is silent but reachable: the timeout drops the socket and
    // the redial loop comes back on a fresh one.
    await reconnected;
    expect(attempts, greaterThanOrEqualTo(2));
    expect(link.currentState, LinkState.connected);

    // An intentional disconnect from here still stays disconnected.
    await link.disconnect();
    final afterDisconnect = attempts;
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(attempts, afterDisconnect);
    expect(link.currentState, LinkState.disconnected);
  });

  test('a link that timed out against a silent peer recovers when it answers',
      () async {
    device = await _DeviceInfoServer.start(answer: false);
    await newLink(requestTimeout: const Duration(milliseconds: 20));
    final reconnected =
        link.state.firstWhere((state) => state == LinkState.connected);

    await expectLater(link.deviceInfo(), throwsA(isA<DeviceCommandError>()));
    device.answer = true;
    await reconnected;

    final info = await link.deviceInfo();
    expect(info.firmwareVerCode, 14);
  });

  test('disconnecting during an outage stops the retry loop', () async {
    device = await _DeviceInfoServer.start();
    var attempts = 0;
    await newLink(socketConnector: (host, port, timeout) async {
      attempts++;
      return Socket.connect(host, port, timeout: timeout);
    });
    final dropped =
        link.state.firstWhere((state) => state == LinkState.disconnected);

    await device.dropSockets();
    await dropped;
    // The loop is backing off now; hanging up must cancel it even though
    // the server is still reachable and a redial would succeed.
    await link.disconnect();
    final afterDisconnect = attempts;
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(attempts, afterDisconnect);
    expect(link.currentState, LinkState.disconnected);
  });

  test('a failed manual connect during an outage resumes retrying', () async {
    device = await _DeviceInfoServer.start();
    await newLink();
    final dropped =
        link.state.firstWhere((state) => state == LinkState.disconnected);
    final reconnected =
        link.state.firstWhere((state) => state == LinkState.connected);

    await device.dropSockets();
    await dropped;
    await device.stopListening();
    // Manual dial while the peer is down: fails, and must not cancel the
    // retry loop the drop started.
    await expectLater(link.connect(), throwsA(isA<SocketException>()));
    await device.listenAgain();
    await reconnected;

    final info = await link.deviceInfo();
    expect(info.firmwareVerCode, 14);
  });

  test("a superseded socket's late close cannot fail the new connection",
      () async {
    device = await _DeviceInfoServer.start();
    final first = _FakeSocket();
    final second = _FakeSocket();
    final dials = [first, second];
    await newLink(
      autoReconnect: false,
      socketConnector: (host, port, timeout) async => dials.removeAt(0),
    );

    // Hang up and reconnect the same link object. The fake's close()
    // completes without delivering its stream-done event, so that event
    // is still to come when the second socket is adopted.
    await link.disconnect();
    await link.connect();
    expect(link.currentState, LinkState.connected);

    var completed = false;
    final infoFuture = link.deviceInfo().then((info) {
      completed = true;
      return info;
    });
    // Let the request reach the second socket, then fire the first
    // socket's late close event at the pending request.
    await Future<void>.delayed(const Duration(milliseconds: 20));
    first.emitDone();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(completed, isFalse);
    expect(link.currentState, LinkState.connected);

    second.emitFrame([respCodeDeviceInfo, 14, 32, 4]);
    final info = await infoFuture;
    expect(info.firmwareVerCode, 14);
  });

  test('sendFrame writes through and a failed write drops and redials',
      () async {
    final (first, second) = await newFakeLink();
    await link.sendFrame(Uint8List.fromList([cmdGetContacts]));
    expect(first.written, hasLength(1));

    final reconnected =
        link.state.firstWhere((state) => state == LinkState.connected);
    first.writeError = const SocketException('gone');
    await expectLater(
      link.sendFrame(Uint8List.fromList([cmdGetContacts])),
      throwsDisconnected(),
    );
    await reconnected;
    expect(link.currentState, LinkState.connected);

    second.writeError = StateError('closed');
    await expectLater(
      link.sendFrame(Uint8List.fromList([cmdGetContacts])),
      throwsDisconnected(),
    );
  });

  test('a failed request write drops the socket and redials', () async {
    final (first, second) = await newFakeLink();
    final reconnected =
        link.state.firstWhere((state) => state == LinkState.connected);

    first.writeError = const SocketException('gone');
    await expectLater(link.deviceInfo(), throwsDisconnected());
    await reconnected;
    expect(link.currentState, LinkState.connected);

    second.writeError = StateError('closed');
    await expectLater(link.deviceInfo(), throwsDisconnected());
  });

  test('a failed lifecycle write drops the socket and redials', () async {
    final (first, second) = await newFakeLink();
    final reconnected =
        link.state.firstWhere((state) => state == LinkState.connected);

    first.writeError = const SocketException('gone');
    await expectLater(link.reboot(), throwsDisconnected());
    await reconnected;
    expect(link.currentState, LinkState.connected);

    second.writeError = StateError('closed');
    await expectLater(link.shutdown(), throwsDisconnected());
  });

  test('disconnecting while a redial is in flight discards the late socket',
      () async {
    device = await _DeviceInfoServer.start();
    final first = _FakeSocket();
    final second = _FakeSocket();
    final gate = Completer<Socket>();
    final dialStarted = Completer<void>();
    var dials = 0;
    link = TcpDeviceLink(
      host: '127.0.0.1',
      port: device.port,
      reconnectDelay: const Duration(milliseconds: 5),
      socketConnector: (host, port, timeout) {
        dials++;
        if (dials == 1) return Future<Socket>.value(first);
        dialStarted.complete();
        return gate.future;
      },
    );
    await link.connect();
    final dropped =
        link.state.firstWhere((state) => state == LinkState.disconnected);

    first.emitDone();
    await dropped;
    await dialStarted.future; // redial is now blocked in the connector
    await link.disconnect();
    gate.complete(second);
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(second.destroyed, isTrue);
    expect(link.currentState, LinkState.disconnected);
  });

  test('an intentional disconnect during a timeout teardown stays down',
      () async {
    device = await _DeviceInfoServer.start();
    final first = _FakeSocket();
    final second = _FakeSocket();
    final dials = [first, second];
    var attempts = 0;
    link = TcpDeviceLink(
      host: '127.0.0.1',
      port: device.port,
      requestTimeout: const Duration(milliseconds: 20),
      reconnectDelay: const Duration(milliseconds: 5),
      socketConnector: (host, port, timeout) async {
        attempts++;
        return dials.removeAt(0);
      },
    );
    await link.connect();

    // The reply never comes (fake socket stays silent), so the request
    // times out and the link starts its unexpected-loss teardown, which
    // waits for the socket to close. Hold that close open.
    first.closeGate = Completer<void>();
    final expectation = expectLater(
      link.deviceInfo(),
      throwsA(isA<DeviceCommandError>()
          .having((e) => e.kind, 'kind', DeviceCommandErrorKind.timeout)),
    );
    await first.closeStarted.future;

    // The operator hangs up while the teardown is still closing the old
    // socket. That intentional disconnect must win: when the teardown
    // resumes it must not schedule a redial over it.
    await link.disconnect();
    first.closeGate!.complete();
    await expectation;
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(attempts, 1);
    expect(link.currentState, LinkState.disconnected);
  });

  test('a stream error drops the link like a close', () async {
    final (first, _) = await newFakeLink(autoReconnect: false);
    final dropped =
        link.state.firstWhere((state) => state == LinkState.disconnected);

    first.emitError();
    await dropped;

    expect(link.currentState, LinkState.disconnected);
    await expectLater(link.deviceInfo(), throwsDisconnected());
  });
}

/// A minimal companion that answers every received frame with a canned
/// DEVICE_INFO reply. With [answer] false it stays silent.
class _DeviceInfoServer {
  _DeviceInfoServer._(this._server, this._answer) : _port = _server.port {
    _server.listen(_accept);
  }

  ServerSocket _server;
  final int _port;
  bool _answer;
  final List<Socket> _sockets = [];

  /// When false the server stays silent (a present but wedged peer).
  set answer(bool value) => _answer = value;

  /// Optional delay before each reply, to keep a request in flight.
  Duration replyDelay = Duration.zero;

  int get port => _port;

  static Future<_DeviceInfoServer> start({bool answer = true}) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    return _DeviceInfoServer._(server, answer);
  }

  // [respCodeDeviceInfo, fw=14, maxContacts/2=32, maxChannels=4].
  static final Uint8List _infoPayload =
      Uint8List.fromList([respCodeDeviceInfo, 14, 32, 4]);

  void _accept(Socket socket) {
    _sockets.add(socket);
    socket.listen((data) async {
      if (!_answer || data.isEmpty) return;
      if (replyDelay > Duration.zero) await Future<void>.delayed(replyDelay);
      try {
        socket.add(<int>[
          frameOutboundPrefix,
          _infoPayload.length & 0xFF,
          (_infoPayload.length >> 8) & 0xFF,
          ..._infoPayload,
        ]);
      } catch (_) {
        // The client hung up while the delayed reply was pending.
      }
    }, onError: (_) {});
  }

  Future<void> dropSockets() async {
    for (final socket in _sockets) {
      socket.destroy();
    }
    _sockets.clear();
  }

  /// Close only the listening socket, so redials are refused. Established
  /// sockets are unaffected; use [dropSockets] for those.
  Future<void> stopListening() => _server.close();

  /// Listen again on the original port after [stopListening].
  Future<void> listenAgain() async {
    _server = await ServerSocket.bind(InternetAddress.loopbackIPv4, _port);
    _server.listen(_accept);
  }

  Future<void> close() async {
    await dropSockets();
    try {
      await _server.close();
    } catch (_) {
      // Already closed by stopListening.
    }
  }
}

/// A controllable client socket: writes are recorded, inbound frames and
/// the stream-done event are emitted by hand, and [close] completes
/// without delivering done. Members the link never calls fall through
/// [noSuchMethod].
class _FakeSocket extends Stream<Uint8List> implements Socket {
  final _controller = StreamController<Uint8List>();
  final _done = Completer<void>();
  final written = <Uint8List>[];

  /// When set, [add] throws this instead of recording the write.
  Object? writeError;

  /// When set, [close] waits for it before completing, so a test can hold
  /// a teardown open mid-close. [closeStarted] completes when [close] is
  /// first entered.
  Completer<void>? closeGate;
  final closeStarted = Completer<void>();

  bool destroyed = false;

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) =>
      _controller.stream.listen(
        onData,
        onError: onError,
        onDone: onDone,
        cancelOnError: cancelOnError,
      );

  @override
  Future<void> get done => _done.future;

  @override
  void add(List<int> data) {
    final error = writeError;
    if (error != null) throw error;
    written.add(Uint8List.fromList(data));
  }

  @override
  Future<void> flush() => Future<void>.value();

  @override
  bool setOption(SocketOption option, bool enabled) => true;

  @override
  Future<void> close() async {
    if (!closeStarted.isCompleted) closeStarted.complete();
    final gate = closeGate;
    if (gate != null) await gate.future;
    if (!_done.isCompleted) _done.complete();
  }

  @override
  void destroy() {
    destroyed = true;
    if (!_done.isCompleted) _done.complete();
    _controller.close();
  }

  /// Deliver the stream-done event a real socket sends after close.
  void emitDone() => _controller.close();

  /// Deliver a stream error, as a reset peer produces.
  void emitError() => _controller.addError(const SocketException('reset'));

  /// Deliver one outbound (`>`) framed payload, as the companion sends.
  void emitFrame(List<int> payload) {
    _controller.add(Uint8List.fromList(<int>[
      frameOutboundPrefix,
      payload.length & 0xFF,
      (payload.length >> 8) & 0xFF,
      ...payload,
    ]));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
