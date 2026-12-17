import 'dart:async';
import 'dart:typed_data';

import 'package:mesh_protocol/mesh_protocol.dart';

import 'errors.dart';
import 'passive_connect_link.dart';
import 'radio_link.dart';

/// An in-memory shared radio bus. Fake links attached to the same bus receive
/// one another's transmissions, modelling over-air delivery.
class FakeRadioBus {
  final List<FakeDeviceLink> _links = [];

  void attach(FakeDeviceLink link) => _links.add(link);
  void detach(FakeDeviceLink link) => _links.remove(link);

  void transmit(FakeDeviceLink from, Uint8List packet, double snr, int rssi) {
    for (final link in _links) {
      if (identical(link, from)) continue;
      link.deliver(snr, rssi, _consumeDirectRoute(packet));
    }
  }

  /// Model the final direct-route hop: a receiving endpoint sees the path hash
  /// count decremented. Trace uses its path field for SNR accumulation and is
  /// exempt. Flood routes accumulate paths and are left untouched.
  static Uint8List _consumeDirectRoute(Uint8List raw) {
    final packet = Packet.readFrom(raw);
    if (packet == null ||
        packet.payloadType == payloadTypeTrace ||
        !packet.isRouteDirect ||
        packet.pathHashCount == 0) {
      return packet?.writeTo() ?? raw;
    }
    final hashSize = packet.pathHashSize;
    final count = packet.pathHashCount - 1;
    packet
      ..path = Uint8List.fromList(packet.path.sublist(hashSize))
      ..pathLenByte = PathUtils.encodePathLen(hashSize, count);
    return packet.writeTo();
  }
}

/// A stock-companion simulator implementing [RadioLink] entirely in memory.
///
/// It answers `DEVICE_QUERY`/`APP_START`/battery requests with configurable
/// values and treats every `CMD_SEND_RAW_PACKET` as a transmission on the
/// attached [FakeRadioBus], which delivers it to peers as `LOG_RX_DATA`.
class FakeDeviceLink
    implements RadioLink, PassiveConnectLink, CancelableConnect {
  FakeDeviceLink({
    this.deviceInfo_ = const DeviceInfo(),
    this.radioParams_ = const RadioParams(
      frequencyHz: 915000000,
      bandwidthHz: 250000,
      spreadingFactor: 10,
      codingRate: 5,
    ),
    this.batteryReading_ = const BatteryReading(
      millivolts: 4000,
      storageUsedKb: 12,
      storageTotalKb: 1024,
    ),
    this.snr = 6.0,
    this.rssi = -70,
    this.bus,
    this.deviceNodeName = 'Fake companion',
    this.maxTxPower = 22,
    this.noiseFloorDbm = -110,
    this.connectFailures = 0,
    this.rebootDisconnects = false,
    Uint8List? allowedRepeatFreq,
  }) : allowedRepeatFreq = allowedRepeatFreq ?? Uint8List(0);

  final DeviceInfo deviceInfo_;
  final RadioParams radioParams_;

  /// Mutable so tests can model the battery ageing between reads.
  BatteryReading? batteryReading_;
  final double snr;
  final int rssi;
  final FakeRadioBus? bus;

  /// Model the device dropping the link while rebooting.
  final bool rebootDisconnects;

  /// Raw `CMD_GET_ALLOWED_REPEAT_FREQ` ranges returned by this simulator.
  final Uint8List allowedRepeatFreq;

  final String deviceNodeName;

  /// Maximum TX power reported by the simulated device's `SELF_INFO`.
  final int maxTxPower;

  /// Noise floor reported by `CMD_GET_STATS` + `STATS_TYPE_RADIO`.
  final int noiseFloorDbm;

  /// Number of initial [connect] calls that should fail (for backoff tests).
  int connectFailures;

  /// Injected lifecycle failures for tests.
  Object? rebootError;
  Object? shutdownError;

  final _stateController = StreamController<LinkState>.broadcast();
  final _pushesController = StreamController<Uint8List>.broadcast();
  LinkState _state = LinkState.disconnected;
  RawRxListener? _rawRxListener;
  // Both initialize lazily from the constructed parameter set, so reading
  // either before the other never observes an uninitialized field.
  late RadioParams _currentParams = radioParams_;
  late final RadioParams _initialParams = _currentParams;

  /// Every packet this link transmitted (for test assertions).
  final List<Uint8List> transmitted = [];

  /// Priority argument for each [sendRawPacket], parallel to [transmitted].
  final List<int> transmitPriorities = [];

  /// Names of every [RadioLink] method invoked on this fake, in order. Lets a
  /// test distinguish handshake/query calls from state-changing writes.
  final List<String> calls = [];

  /// Test hooks that hold a reply until completed, modelling device latency.
  Completer<void>? batteryAck;
  Object? batteryError;
  int batteryReads = 0;
  Completer<void>? rawTxAck;
  Object? rawTxError;

  Completer<void>? radioParamsAck;
  Completer<void>? txPowerAck;
  Completer<void>? tuningAck;
  Completer<void>? selfInfoAck;

  /// Test hooks that make the corresponding operation fail.
  DeviceCommandError? radioParamsError;
  DeviceCommandError? tuningError;
  DeviceCommandError? selfInfoError;
  DeviceCommandError? deviceInfoError;
  DeviceCommandError? tuningParamsError;

  /// Last optional client-repeat byte sent with [setRadioParams].
  bool? lastClientRepeat;

  Future<void> _wait(Completer<void>? ack) async {
    if (ack != null) await ack.future;
  }

  void _dropLink() {
    if (_state == LinkState.disconnected) return;
    bus?.detach(this);
    _state = LinkState.disconnected;
    _stateController.add(_state);
  }

  /// Simulate an unexpected link drop, as when the radio goes out of range.
  void simulateDrop() => _dropLink();

  @override
  Stream<LinkState> get state => _stateController.stream;

  @override
  LinkState get currentState => _state;

  @override
  Future<void> connect() async {
    calls.add('connect');
    if (_state == LinkState.connected) return;
    if (connectFailures > 0) {
      connectFailures--;
      throw StateError('simulated connect failure');
    }
    _state = LinkState.connected;
    _stateController.add(_state);
    bus?.attach(this);
  }

  @override
  Future<void> disconnect() async {
    calls.add('disconnect');
    passiveRequested = false;
    _dropLink();
  }

  /// True while the test fake is modelling an armed OS-level connect request.
  bool passiveRequested = false;
  int passiveStarts = 0;
  int passiveStops = 0;
  int cancelCalls = 0;

  @override
  Future<void> startPassiveConnect() async {
    calls.add('startPassiveConnect');
    passiveStarts++;
    passiveRequested = true;
  }

  @override
  Future<void> stopPassiveConnect() async {
    calls.add('stopPassiveConnect');
    passiveStops++;
    passiveRequested = false;
  }

  @override
  Future<void> cancelInFlightConnect() async {
    calls.add('cancelInFlightConnect');
    cancelCalls++;
    await disconnect();
  }

  /// Model the OS restoring the link while a passive request is armed.
  Future<void> simulatePassiveConnect() async {
    passiveRequested = false;
    await connect();
  }

  @override
  void setRawRxListener(RawRxListener? listener) {
    calls.add('setRawRxListener');
    _rawRxListener = listener;
  }

  @override
  Stream<Uint8List> get pushes => _pushesController.stream;

  /// Fire-and-forget frame writes, in arrival order (for test assertions).
  final List<Uint8List> sentFrames = [];

  @override
  Future<void> sendFrame(Uint8List frame) async {
    calls.add('sendFrame');
    sentFrames.add(Uint8List.fromList(frame));
    // The in-band fake peer sees every companion command frame, not just
    // raw TX.
    frameHandler?.call(Uint8List.fromList(frame));
  }

  /// Inject an inbound frame as the device would emit it (e.g. a login push).
  void simulatePush(Uint8List frame) {
    if (!_pushesController.isClosed) {
      _pushesController.add(Uint8List.fromList(frame));
    }
  }

  @override
  Future<void> sendRawPacket(Uint8List packet, [int priority = 0]) async {
    calls.add('sendRawPacket');
    if (rawTxError != null) throw rawTxError!;
    _txCount++;
    final lost = dropPredicate?.call(_txCount) ??
        (dropEveryNthTx != null && _txCount % dropEveryNthTx! == 0);
    if (lost) {
      calls.add('sendRawPacket-dropped');
      return;
    }
    if (txHandler != null && !await txHandler!(packet, priority)) {
      calls.add('sendRawPacket-dropped');
      return;
    }
    transmitted.add(Uint8List.fromList(packet));
    transmitPriorities.add(priority);
    bus?.transmit(this, packet, snr, rssi);
    await _wait(rawTxAck);
  }

  @override
  Future<BinaryRequestSent> sendBinaryRequest(
      Contact contact, List<int> reqData) async {
    calls.add('sendBinaryRequest');
    if (rawTxError != null) throw rawTxError!;
    _txCount++;
    final tag = (_binaryTag = (_binaryTag + 1) & 0xFFFFFFFF);
    final lost = dropPredicate?.call(_txCount) ??
        (dropEveryNthTx != null && _txCount % dropEveryNthTx! == 0);
    if (lost) {
      // Air loss is invisible at the command layer: the companion still
      // queued the datagram, the node just never got it.
      calls.add('sendBinaryRequest-dropped');
      return BinaryRequestSent(tag: tag, flooded: false, estTimeoutMs: 0);
    }
    if (binaryRequestHandler != null) {
      await binaryRequestHandler!(contact, reqData, tag);
    }
    return BinaryRequestSent(tag: tag, flooded: false, estTimeoutMs: 0);
  }

  @override
  Future<void> setContactPath(Contact contact,
      {required List<int> path, required int encodedPathLen}) async {
    calls.add('setContactPath');
    contactPathWrites.add((
      contact: contact,
      path: Uint8List.fromList(path),
      encodedPathLen: encodedPathLen,
    ));
  }

  /// When set, every Nth `sendRawPacket` is silently dropped (models link
  /// loss). The drop counter increments for every attempted send.
  ///
  /// Strictly periodic loss is a pathological model: a retry that always sends
  /// the same bytes in the same order can lock step with it and never get
  /// through (real air loss is not that regular). Prefer [dropPredicate] for a
  /// deterministic but non-periodic pattern.
  int? dropEveryNthTx;

  /// Decides whether the send numbered [txCount] (1-based) is lost. Overrides
  /// [dropEveryNthTx], so a test can model scattered loss with a seeded hash.
  bool Function(int txCount)? dropPredicate;

  /// Optional in-band handler invoked for every transmitted packet. Return
  /// false to drop the packet before it reaches any listener. Useful for
  /// wiring a synchronous fake peer into the link.
  ///
  /// Only raw on-air packets (from `sendRawPacket`) hit this hook, carrying
  /// the raw packet bytes. Companion command frames (from `sendFrame`) go
  /// to [frameHandler].
  Future<bool> Function(Uint8List packet, int priority)? txHandler;

  /// Optional in-band handler invoked for every `CMD_SEND_BINARY_REQ`,
  /// exactly as the companion would encrypt `tag(4) | [reqData...]` and hand
  /// it to the mesh. Return without pushing anything to model a node that
  /// stays silent (the transfer recovers via its own asks).
  Future<void> Function(Contact contact, List<int> reqData, int tag)?
      binaryRequestHandler;

  /// Optional in-band handler invoked for every companion command frame
  /// written with `sendFrame` (e.g. `CMD_GET_CONTACTS`, `CMD_SEND_LOGIN`).
  /// The frame is the raw command frame (`frame[0]` = command code).
  void Function(Uint8List frame)? frameHandler;

  /// Every `setContactPath` call, in order. The fake does not rewrite the
  /// passed [Contact] object — neither does the real link; the companion is
  /// the source of truth for routing.
  final List<({Contact contact, Uint8List path, int encodedPathLen})>
      contactPathWrites = [];

  int _binaryTag = 0;

  int _txCount = 0;

  /// Deliver an over-air frame to this link as `LOG_RX_DATA`.
  void deliver(double frameSnr, int frameRssi, Uint8List packet) {
    _rawRxListener?.call(frameSnr, frameRssi, Uint8List.fromList(packet));
  }

  @override
  Future<DeviceInfo> deviceInfo() async {
    calls.add('deviceInfo');
    if (deviceInfoError != null) throw deviceInfoError!;
    return deviceInfo_;
  }

  @override
  Future<ParsedSelfInfo> selfInfo() async {
    calls.add('selfInfo');
    if (selfInfoError != null) throw selfInfoError!;
    await _wait(selfInfoAck);
    return ParsedSelfInfo(
      publicKey: Uint8List(32),
      radioParams: _currentParams,
      nodeName: deviceNodeName,
      txPowerDbm: _currentParams.txPowerDbm,
      maxTxPower: maxTxPower,
      latitude: 0,
      longitude: 0,
      advType: advTypeChat,
    );
  }

  @override
  Future<RadioParams> radioParams() async {
    calls.add('radioParams');
    return _currentParams;
  }

  @override
  Future<RadioStats> radioStats() async {
    calls.add('radioStats');
    return RadioStats(
      noiseFloorDbm: noiseFloorDbm,
      lastRssiDbm: rssi,
      lastSnrScaled: (snr * 4).round(),
      txAirSecs: 0,
      rxAirSecs: 0,
    );
  }

  @override
  Future<void> setRadioParams(RadioParams params, {bool? clientRepeat}) async {
    calls.add('setRadioParams');
    lastClientRepeat = clientRepeat;
    if (radioParamsError != null) throw radioParamsError!;
    await _wait(radioParamsAck);
    _currentParams = params;
  }

  @override
  Future<void> setTxPower(int dbm) async {
    calls.add('setTxPower');
    await _wait(txPowerAck);
    _currentParams = RadioParams(
      frequencyHz: _currentParams.frequencyHz,
      bandwidthHz: _currentParams.bandwidthHz,
      spreadingFactor: _currentParams.spreadingFactor,
      codingRate: _currentParams.codingRate,
      txPowerDbm: dbm,
    );
  }

  @override
  Future<void> reboot() async {
    calls.add('reboot');
    if (rebootError != null) throw rebootError!;
    rebootRequests++;
    if (rebootDisconnects) _dropLink();
  }

  @override
  Future<void> shutdown() async {
    calls.add('shutdown');
    cliCommands.add('poweroff');
    if (shutdownError != null) throw shutdownError!;
    shutdownRequests++;
    _dropLink();
  }

  @override
  Future<TuningParams> tuningParams() async {
    calls.add('tuningParams');
    if (tuningParamsError != null) throw tuningParamsError!;
    return _tuning;
  }

  @override
  Future<void> setTuningParams(TuningParams params) async {
    calls.add('setTuningParams');
    if (tuningError != null) throw tuningError!;
    await _wait(tuningAck);
    _tuning = params;
  }

  @override
  Future<void> setPathHashMode(int mode) async {
    calls.add('setPathHashMode');
    pathHashMode = mode;
  }

  @override
  Future<String> runCliCommand(String command) async {
    calls.add('runCliCommand');
    cliCommands.add(command);
    return cliReply;
  }

  @override
  Future<Uint8List> getAllowedRepeatFreq() async {
    calls.add('getAllowedRepeatFreq');
    return allowedRepeatFreq;
  }

  int rebootRequests = 0;
  int shutdownRequests = 0;

  TuningParams _tuning =
      const TuningParams(rxDelayBaseMs: 0, airtimeFactorMs: 0);

  @override
  Future<void> setFloodScope(List<int>? key) async {
    calls.add('setFloodScope');
    floodScopes.add(key == null ? null : Uint8List.fromList(key));
  }

  /// Every scope set via [setFloodScope], in order (null = reset).
  final List<Uint8List?> floodScopes = [];

  /// Last path-hash mode set via [setPathHashMode].
  int pathHashMode = 0;

  /// Every CLI command received (for test assertions).
  final List<String> cliCommands = [];
  String cliReply = '';

  @override
  Future<BatteryReading?> battery() async {
    calls.add('battery');
    batteryReads++;
    if (batteryError != null) throw batteryError!;
    await _wait(batteryAck);
    return batteryReading_;
  }

  /// Original params before any `setRadioParams` call.
  RadioParams get initialRadioParams => _initialParams;
}
