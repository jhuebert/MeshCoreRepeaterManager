import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:mesh_protocol/mesh_protocol.dart';

import 'errors.dart';
import 'radio_link.dart';

/// Opens the TCP socket for [TcpDeviceLink].
typedef TcpSocketConnector = Future<Socket> Function(
  String host,
  int port,
  Duration timeout,
);

Future<Socket> _connectSocket(String host, int port, Duration timeout) =>
    Socket.connect(host, port, timeout: timeout);

/// [RadioLink] over TCP using the serial (`'<'`/`'>'`) framing.
///
/// Used for WiFi/Ethernet companion devices and for development against a
/// simulator.
class TcpDeviceLink implements RadioLink {
  TcpDeviceLink({
    required this.host,
    this.port = defaultCompanionPort,
    this.requestTimeout = const Duration(seconds: 5),
    this.transmitTimeout = const Duration(seconds: 30),
    this.replyDrainTimeout = const Duration(seconds: 5),
    this.autoReconnect = true,
    this.reconnectDelay = const Duration(milliseconds: 500),
    this.onLog,
    this.socketConnector = _connectSocket,
  });

  final String host;
  final int port;
  final Duration requestTimeout;

  /// How long to wait for the physical radio to acknowledge a raw transmit.
  ///
  /// Stock firmware replies as soon as the packet is queued, but other
  /// companion implementations may wait for the on-air transmission (including
  /// duty-cycle/LBT deferral), so this must be much longer than
  /// [requestTimeout].
  final Duration transmitTimeout;

  /// How long to keep a timed-out transmit reply quarantined before allowing
  /// the next request to start.
  final Duration replyDrainTimeout;

  /// Whether to redial the companion after an unexpected socket loss.
  ///
  /// A suspended laptop, a WiFi reassociation or a companion reboot all look
  /// the same from here: the socket dies on its own, or a request times out
  /// against a peer that has gone silent. Without this the link stays dead
  /// until the operator reconnects by hand. An intentional [disconnect]
  /// never reconnects.
  final bool autoReconnect;

  /// Base delay before the first reconnect attempt. It doubles after every
  /// failed attempt up to [_maxReconnectDelay]. Values below 10ms are
  /// clamped so a zero delay cannot spin against the companion.
  final Duration reconnectDelay;

  final void Function(String message)? onLog;
  final TcpSocketConnector socketConnector;

  // A device only sends radio→app (outbound '>') frames.
  final SerialFrameCodec _codec =
      SerialFrameCodec(direction: FrameDirection.outbound);
  final _stateController = StreamController<LinkState>.broadcast();
  final _pushesController = StreamController<Uint8List>.broadcast();
  LinkState _state = LinkState.disconnected;
  Socket? _socket;
  RawRxListener? _rawRxListener;

  Completer<Uint8List>? _pending;
  Set<int> _expected = const {};
  Future<void> _lock = Future<void>.value();

  /// Replies that may still arrive for a timed-out transmit.
  ///
  /// The device link has no request ids, so a late `OK`/`ERR` must be discarded
  /// before it can complete a different request.
  final List<_StaleReply> _staleReplies = [];
  Completer<void>? _staleWaiter;

  /// Invalidates an in-flight [Socket.connect] when the connection is canceled.
  ///
  /// `dart:io` cannot abort a connecting socket, so a canceled attempt is left
  /// to unwind and its socket is discarded instead of becoming the live link.
  int _connectGeneration = 0;

  /// Generation of the running auto-reconnect loop, or null when none is.
  ///
  /// Tracked separately from [_connectGeneration] so a loop can tell whether
  /// it is still the live loop when it exits, and so a failed manual
  /// [connect] can resume retrying instead of silently cancelling retries.
  int? _reconnectGeneration;

  static const Duration _dialTimeout = Duration(seconds: 10);
  static const Duration _maxReconnectDelay = Duration(seconds: 15);

  @override
  Stream<LinkState> get state => _stateController.stream;

  @override
  LinkState get currentState => _state;

  void _setState(LinkState value) {
    _state = value;
    if (!_stateController.isClosed) _stateController.add(value);
  }

  @override
  Future<void> connect() async {
    if (_state == LinkState.connected) return;
    // A manual attempt cancels the running retry loop (generation bump
    // below). Remember it was running so a failed attempt resumes it
    // instead of leaving the link dead with nobody retrying.
    final wasReconnecting = _reconnectGeneration != null;
    final generation = ++_connectGeneration;
    _setState(LinkState.connecting);
    try {
      final socket = await socketConnector(host, port, _dialTimeout);
      if (generation != _connectGeneration) {
        socket.destroy();
        return;
      }
      _adopt(socket);
      _setState(LinkState.connected);
    } catch (e) {
      if (generation == _connectGeneration) {
        _setState(LinkState.disconnected);
        if (wasReconnecting) _scheduleReconnect();
      }
      rethrow;
    }
  }

  /// Bring a freshly dialed socket up as the live link.
  void _adopt(Socket socket) {
    socket.setOption(SocketOption.tcpNoDelay, true);
    _socket = socket;
    _codec.reset();
    // `listen` reports link state, but a failed write can also complete
    // `done` with the same error. Observe it so a closed peer never leaves an
    // unhandled asynchronous error behind.
    unawaited(socket.done.catchError((_) {}));
    socket.listen(
      // Data from a superseded socket must not feed the shared codec or a
      // newer connection's pending request.
      (data) {
        if (identical(_socket, socket)) _onData(data);
      },
      onError: (Object e) => _onLinkLost(socket, 'device link error: $e'),
      onDone: () => _onLinkLost(socket, 'device link closed'),
      cancelOnError: true,
    );
  }

  /// The live socket died on its own (peer closed, network gone). Fail any
  /// pending request with the typed error, then redial when [autoReconnect]
  /// is on. A stale socket (replaced or disconnected already) is ignored so
  /// its late events cannot touch a newer connection.
  void _onLinkLost(Socket socket, String reason) {
    if (!identical(_socket, socket)) return;
    _socket = null;
    _failAll(DeviceCommandError.disconnected(message: reason));
    _setState(LinkState.disconnected);
    if (autoReconnect) {
      onLog?.call('[TcpDeviceLink] $reason; reconnecting');
      _scheduleReconnect();
    }
  }

  /// A write to the live socket failed. Treat it exactly like a lost
  /// socket: fail the pending request (if any), drop the socket so its
  /// late stream events are ignored as stale, and redial. Without this a
  /// failed write left a dead socket marked connected until its stream
  /// happened to report the loss.
  void _socketFailed(Socket socket, String reason) {
    if (!identical(_socket, socket)) return;
    _onLinkLost(socket, reason);
    socket.destroy();
  }

  /// Start the redial loop for the current generation, unless one for it
  /// is already running.
  void _scheduleReconnect() {
    if (!autoReconnect) return;
    if (_reconnectGeneration == _connectGeneration) return;
    final generation = _connectGeneration;
    _reconnectGeneration = generation;
    unawaited(_autoReconnect(generation));
  }

  /// Redial the companion after an unexpected loss, backing off between
  /// attempts. Stops as soon as [disconnect] (or another [connect]) bumps the
  /// generation, so an intentional disconnect never resurrects the link.
  /// Emits [LinkState.connecting] around each dial so subscribers can tell
  /// a retry is in progress from a settled disconnect.
  Future<void> _autoReconnect(int generation) async {
    try {
      var delay = reconnectDelay;
      if (delay < const Duration(milliseconds: 10)) {
        delay = const Duration(milliseconds: 10);
      }
      if (delay > _maxReconnectDelay) delay = _maxReconnectDelay;
      for (var attempt = 1;; attempt++) {
        await Future<void>.delayed(delay);
        if (generation != _connectGeneration) return;
        final doubled = delay * 2;
        delay = doubled > _maxReconnectDelay ? _maxReconnectDelay : doubled;
        try {
          _setState(LinkState.connecting);
          final socket = await socketConnector(host, port, _dialTimeout);
          if (generation != _connectGeneration) {
            socket.destroy();
            return;
          }
          _adopt(socket);
          _setState(LinkState.connected);
          onLog?.call('[TcpDeviceLink] reconnected after $attempt attempt(s)');
          return;
        } catch (e) {
          if (generation == _connectGeneration) {
            _setState(LinkState.disconnected);
          }
          onLog?.call('[TcpDeviceLink] reconnect attempt $attempt failed: $e');
        }
      }
    } finally {
      if (_reconnectGeneration == generation) _reconnectGeneration = null;
    }
  }

  @override
  Future<void> disconnect() => _disconnect();

  /// Tear the link down. With [unexpected] the loss is treated like a
  /// dropped socket (a reply timeout against a silent peer looks exactly
  /// like a network outage from here) and the redial loop is scheduled;
  /// a plain [disconnect] is the operator hanging up and never redials.
  Future<void> _disconnect({bool unexpected = false}) async {
    final generation = ++_connectGeneration;
    _reconnectGeneration = null;
    final socket = _socket;
    _socket = null;
    _failAll(const DeviceCommandError.disconnected(message: 'disconnected'));
    await socket?.close();
    await socket?.done.catchError((_) {});
    // A newer connect/disconnect may have superseded this teardown while
    // the socket was closing (an intentional disconnect landing during a
    // timeout teardown, say). It owns the state now: reporting
    // disconnected, or scheduling a redial for an unexpected loss, would
    // resurrect a link the operator just hung up.
    if (generation != _connectGeneration) return;
    _setState(LinkState.disconnected);
    if (unexpected) _scheduleReconnect();
  }

  @override
  void setRawRxListener(RawRxListener? listener) => _rawRxListener = listener;

  @override
  Stream<Uint8List> get pushes => _pushesController.stream;

  @override
  Future<void> sendFrame(Uint8List frame) {
    return _runExclusive(() async {
      await _drainStaleReplies();
      final socket = _requireSocket();
      try {
        socket.add(_codec.encodeFrame(frame, prefix: frameInboundPrefix));
      } on SocketException catch (e) {
        _socketFailed(socket, 'device write failed: ${e.message}');
        throw DeviceCommandError.disconnected(
          message: 'device write failed: ${e.message}',
        );
      } on StateError catch (e) {
        _socketFailed(socket, 'device write failed: ${e.message}');
        throw DeviceCommandError.disconnected(
          message: 'device write failed: ${e.message}',
        );
      }
    });
  }

  void _onData(Uint8List data) {
    for (final frame in _codec.ingest(data)) {
      if (frame.isEmpty) continue;
      if (!_pushesController.isClosed) {
        _pushesController.add(Uint8List.fromList(frame));
      }
      if (frame[0] == pushCodeLogRxData) {
        final raw = RawRxFrame.parse(frame);
        if (raw != null) _rawRxListener?.call(raw.snr, raw.rssi, raw.raw);
        continue;
      }
      if (_consumeStale(frame[0])) continue;
      final pending = _pending;
      if (pending != null && !pending.isCompleted) {
        if (frame[0] == respCodeErr) {
          _pending = null;
          if (frame.length < 2) {
            pending.completeError(
              const DeviceCommandError.malformed(
                message: 'truncated ERR reply from device',
              ),
            );
          } else {
            pending.completeError(DeviceCommandError.device(frame[1]));
          }
        } else if (_expected.contains(frame[0])) {
          _pending = null;
          pending.complete(frame);
        }
      }
    }
  }

  void _failAll(Object error) {
    final pending = _pending;
    _pending = null;
    _staleReplies.clear();
    _notifyStaleChanged();
    if (pending != null && !pending.isCompleted) pending.completeError(error);
  }

  bool _consumeStale(int code) {
    _pruneStale();
    final index =
        _staleReplies.indexWhere((reply) => reply.expected.contains(code));
    if (index < 0) return false;
    _staleReplies.removeAt(index);
    _notifyStaleChanged();
    return true;
  }

  void _pruneStale() {
    final now = DateTime.now();
    _staleReplies.removeWhere((reply) => !reply.deadline.isAfter(now));
  }

  void _notifyStaleChanged() {
    final waiter = _staleWaiter;
    _staleWaiter = null;
    if (waiter != null && !waiter.isCompleted) waiter.complete();
  }

  /// Wait for late replies to a timed-out transmit before issuing another
  /// request.
  ///
  /// Without request ids a late reply is indistinguishable from the next
  /// request's reply. Waiting keeps the link alive while ensuring the stale
  /// frame is consumed first. The wait is bounded by [replyDrainTimeout].
  Future<void> _drainStaleReplies() async {
    while (true) {
      _pruneStale();
      if (_staleReplies.isEmpty) return;
      final deadline = _staleReplies
          .map((reply) => reply.deadline)
          .reduce((a, b) => a.isBefore(b) ? a : b);
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) continue;
      final waiter = Completer<void>();
      _staleWaiter = waiter;
      try {
        await waiter.future.timeout(remaining, onTimeout: () {});
      } finally {
        if (identical(_staleWaiter, waiter)) _staleWaiter = null;
      }
    }
  }

  /// Serialize request/response exchanges (one outstanding request at a time).
  Future<T> _runExclusive<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _lock = _lock.then((_) async {
      try {
        completer.complete(await action());
      } catch (e, s) {
        completer.completeError(e, s);
      }
    });
    return completer.future;
  }

  Socket _requireSocket() {
    final socket = _socket;
    if (socket == null) {
      throw const DeviceCommandError.disconnected(
        message: 'device link not connected',
      );
    }
    return socket;
  }

  Future<Uint8List> _request(
    Uint8List frame,
    Set<int> expected, {
    Duration? timeout,
    bool keepLinkOnTimeout = false,
  }) {
    return _runExclusive(() async {
      await _drainStaleReplies();
      final socket = _requireSocket();
      final completer = Completer<Uint8List>();
      _pending = completer;
      _expected = expected;
      final effectiveTimeout = timeout ?? requestTimeout;
      try {
        socket.add(_codec.encodeFrame(frame, prefix: frameInboundPrefix));
      } catch (e) {
        // A write to a closing socket can throw `StateError` as well as
        // `SocketException`; either way this request is over and the
        // socket is dead, so drop it and let the redial loop take over.
        _pending = null;
        if (e is SocketException) {
          _socketFailed(socket, 'device write failed: ${e.message}');
          throw DeviceCommandError.disconnected(
            message: 'device write failed: ${e.message}',
          );
        }
        if (e is StateError) {
          _socketFailed(socket, 'device write failed: ${e.message}');
          throw DeviceCommandError.disconnected(
            message: 'device write failed: ${e.message}',
          );
        }
        rethrow;
      }
      try {
        return await completer.future.timeout(effectiveTimeout);
      } on TimeoutException {
        _pending = null;
        if (keepLinkOnTimeout) {
          // A raw transmit may still be in flight. Keep the link and quarantine
          // any late reply instead of dropping the whole session.
          _staleReplies.add(_StaleReply(
            {...expected, respCodeErr},
            DateTime.now().add(replyDrainTimeout),
          ));
        } else {
          // A reply that arrives after the timeout cannot be matched to this
          // request. Drop the connection so it cannot satisfy the next request
          // with the same expected response code. The timeout itself is an
          // unexpected loss (a silent peer is indistinguishable from a
          // network outage), so the fresh socket redials like any other
          // drop; an operator [disconnect] still never resurrects.
          await _disconnect(unexpected: true);
        }
        throw DeviceCommandError.timeout(
          message: 'device reply timed out after '
              '${effectiveTimeout.inMilliseconds}ms',
        );
      } finally {
        _pending = null;
      }
    });
  }

  /// Send a setter and require a definite `OK`; a DISABLED reply preserves its
  /// semantic (the caller maps it to the one-byte DISABLED response).
  Future<void> _requestOk(Uint8List frame) async {
    final reply = await _request(
      frame,
      {respCodeOk, respCodeDisabled},
    );
    if (reply.isEmpty) {
      throw const DeviceCommandError.malformed(
        message: 'empty device reply',
      );
    }
    if (reply[0] == respCodeDisabled) {
      throw const DeviceCommandError.disabled();
    }
    if (reply[0] != respCodeOk) {
      throw DeviceCommandError.malformed(
        message: 'unexpected device reply ${reply[0]}',
      );
    }
  }

  @override
  Future<void> sendRawPacket(Uint8List packet, [int priority = 0]) async {
    // The firmware replies OK/ERR for raw TX. Await it so a stray response
    // cannot be mistaken for another in-flight request's reply. A timeout is
    // left uncorrelated instead of dropping the link, because the radio may
    // still be transmitting.
    await _request(
      DeviceFrames.sendRawPacket(packet, priority),
      {respCodeOk},
      timeout: transmitTimeout,
      keepLinkOnTimeout: true,
    );
  }

  @override
  Future<BinaryRequestSent> sendBinaryRequest(
      Contact contact, List<int> reqData) async {
    // RESP_CODE_SENT carries the tag the companion wove into the request; the
    // reply (if any) arrives later as PUSH_CODE_BINARY_RESPONSE with the same
    // tag on `pushes`.
    final frame = await _request(
      DeviceFrames.binaryRequest(contact.publicKey, reqData),
      {respCodeSent},
    );
    if (frame.length < 10) {
      throw const DeviceCommandError.malformed(
        message: 'truncated SENT reply from device',
      );
    }
    return BinaryRequestSent(
      tag: frame[2] | (frame[3] << 8) | (frame[4] << 16) | (frame[5] << 24),
      flooded: frame[1] == 1,
      estTimeoutMs:
          frame[6] | (frame[7] << 8) | (frame[8] << 16) | (frame[9] << 24),
    );
  }

  @override
  Future<void> setContactPath(Contact contact,
      {required List<int> path, required int encodedPathLen}) async {
    // CMD_ADD_UPDATE_CONTACT with the path swapped in — the record the
    // companion's `change_path` concept writes. Everything else about the
    // contact is carried through unchanged.
    final patched = contact.clone()
      ..outPath = Uint8List.fromList(path)
      ..outPathLen = encodedPathLen;
    await _requestOk(
        DeviceFrames.addUpdateContact(patched.toCompanionFrameBody()));
  }

  @override
  Future<DeviceInfo> deviceInfo() async {
    final frame = await _request(
      DeviceFrames.deviceQuery(),
      {respCodeDeviceInfo},
    );
    return parseDeviceInfo(frame);
  }

  @override
  Future<RadioParams> radioParams() async => (await selfInfo()).radioParams;

  @override
  Future<RadioStats> radioStats() async {
    final frame = await _request(
      DeviceFrames.getStats(statsTypeRadio),
      {respCodeStats},
    );
    final stats = RadioStats.parse(frame);
    if (stats == null) {
      throw const DeviceCommandError.malformed(
        message: 'invalid radio stats from device',
      );
    }
    return stats;
  }

  /// Read the full device SELF_INFO (radio params + name + location).
  @override
  Future<ParsedSelfInfo> selfInfo() async {
    final frame = await _request(DeviceFrames.appStart(), {respCodeSelfInfo});
    final info = ParsedSelfInfo.parse(frame);
    if (info == null) {
      throw const DeviceCommandError.malformed(
        message: 'invalid SELF_INFO from device',
      );
    }
    return info;
  }

  @override
  Future<void> setRadioParams(RadioParams params, {bool? clientRepeat}) async {
    await _requestOk(DeviceFrames.setRadioParams(
      params,
      clientRepeat: clientRepeat,
    ));
  }

  @override
  Future<void> setTxPower(int dbm) async {
    await _requestOk(DeviceFrames.setTxPower(dbm));
  }

  @override
  Future<void> reboot() async {
    await _dispatchLifecycle(DeviceFrames.reboot(), 'reboot');
  }

  @override
  Future<void> shutdown() async {
    await _dispatchLifecycle(DeviceFrames.shutdown(), 'shutdown');
  }

  /// Fire-and-forget lifecycle write: flush the transport, but never wait for a
  /// firmware reply (reboot/poweroff do not send one).
  Future<void> _dispatchLifecycle(Uint8List payload, String action) {
    return _runExclusive(() async {
      final socket = _requireSocket();
      try {
        socket.add(
          _codec.encodeFrame(payload, prefix: frameInboundPrefix),
        );
        await socket.flush();
      } on SocketException catch (e) {
        _socketFailed(socket, '$action dispatch failed: ${e.message}');
        throw DeviceCommandError.disconnected(
          message: '$action dispatch failed: ${e.message}',
        );
      } on StateError catch (e) {
        _socketFailed(socket, '$action dispatch failed: ${e.message}');
        throw DeviceCommandError.disconnected(
          message: '$action dispatch failed: ${e.message}',
        );
      }
    });
  }

  @override
  Future<TuningParams> tuningParams() async {
    final frame = await _request(
      DeviceFrames.getTuningParams(),
      {respCodeTuningParams},
    );
    final params = TuningParams.parse(frame);
    if (params == null) {
      throw const DeviceCommandError.malformed(
        message: 'invalid TUNING_PARAMS from device',
      );
    }
    return params;
  }

  @override
  Future<void> setTuningParams(TuningParams params) async {
    await _requestOk(DeviceFrames.setTuningParams(params));
  }

  @override
  Future<void> setPathHashMode(int mode) async {
    await _requestOk(DeviceFrames.setPathHashMode(mode));
  }

  @override
  Future<void> setFloodScope(List<int>? key) async {
    await _requestOk(DeviceFrames.setFloodScope(key));
  }

  @override
  Future<BatteryReading?> battery() async {
    try {
      final frame = await _request(
        DeviceFrames.getBattAndStorage(),
        {respCodeBattAndStorage},
      );
      final r = BufferReader(frame)..skipBytes(1);
      final mv = r.readUInt16Le();
      final used = r.readUInt32Le();
      final total = r.readUInt32Le();
      return BatteryReading(
          millivolts: mv, storageUsedKb: used, storageTotalKb: total);
    } catch (e) {
      onLog?.call('[TcpDeviceLink] battery read failed: $e');
      return null;
    }
  }

  /// Run a CLI command on the device (firmware v14+).
  @override
  Future<String> runCliCommand(String command) async {
    final frame = await _request(
      DeviceFrames.runCliCommand(command),
      {respCodeCliReply, respCodeDisabled},
    );
    if (frame.isNotEmpty && frame[0] == respCodeDisabled) {
      throw const DeviceCommandError.disabled();
    }
    return String.fromCharCodes(frame.length > 1 ? frame.sublist(1) : const []);
  }

  @override
  Future<Uint8List> getAllowedRepeatFreq() async {
    final frame = await _request(
      DeviceFrames.getAllowedRepeatFreq(),
      {respCodeAllowedRepeatFreq},
    );
    if (frame.isEmpty || frame[0] != respCodeAllowedRepeatFreq) {
      throw const DeviceCommandError.malformed(
        message: 'unexpected allowed-repeat-freq reply',
      );
    }
    return Uint8List.fromList(frame.sublist(1));
  }

  /// Parse `RESP_CODE_DEVICE_INFO`.
  static DeviceInfo parseDeviceInfo(Uint8List frame) {
    if (frame.length < 4) {
      throw const DeviceCommandError.malformed(
        message: 'truncated DEVICE_INFO',
      );
    }
    final fw = frame[1];
    final maxContacts = frame[2] * 2;
    final maxChannels = frame[3];
    String cstring(int start, int len) {
      if (frame.length < start + len) return '';
      final bytes = frame.sublist(start, start + len);
      final end = bytes.indexOf(0);
      return String.fromCharCodes(end >= 0 ? bytes.sublist(0, end) : bytes)
          .trim();
    }

    const defaults = DeviceInfo();
    return DeviceInfo(
      firmwareVerCode: fw,
      maxContacts: maxContacts > 0 ? maxContacts : defaults.maxContacts,
      maxChannels: maxChannels > 0 ? maxChannels : defaults.maxChannels,
      manufacturer: cstring(20, 40),
      version: cstring(60, 20),
      clientRepeat: frame.length >= 81 ? frame[80] : 0,
      pathHashMode: frame.length >= 82 ? (frame[81] & 0xFF).clamp(0, 3) : 0,
    );
  }
}

/// A reply that may still arrive for a timed-out raw transmit.
class _StaleReply {
  const _StaleReply(this.expected, this.deadline);

  final Set<int> expected;
  final DateTime deadline;
}
