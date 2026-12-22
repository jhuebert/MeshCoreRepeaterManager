import 'dart:async';
import 'dart:typed_data';

import 'package:device_link/device_link.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_protocol/mesh_protocol.dart';
import 'package:meshcore_repeater_manager/services/ble_device_link.dart';

class _FakeCharacteristic implements BluetoothCharacteristic {
  _FakeCharacteristic(this.uuid);

  @override
  final Guid uuid;
  final StreamController<List<int>> _values = StreamController.broadcast();
  final List<List<int>> writes = [];
  Object? writeError;
  int notifyCalls = 0;

  void emit(List<int> value) => _values.add(value);

  @override
  Stream<List<int>> get onValueReceived => _values.stream;

  @override
  Future<bool> setNotifyValue(bool notify,
      {int timeout = 15, bool forceIndications = false}) async {
    notifyCalls++;
    return true;
  }

  @override
  Future<void> write(List<int> value,
      {bool withoutResponse = false,
      bool allowLongWrite = false,
      int timeout = 15}) async {
    writes.add(List<int>.from(value));
    if (writeError != null) throw writeError!;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeService implements BluetoothService {
  _FakeService(this.characteristics);

  @override
  Guid get uuid => MeshCoreUuids.serviceGuid;

  @override
  final List<BluetoothCharacteristic> characteristics;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeDevice implements BluetoothDevice {
  _FakeDevice() {
    rx = _FakeCharacteristic(Guid(MeshCoreUuids.rx));
    tx = _FakeCharacteristic(Guid(MeshCoreUuids.tx));
    service = _FakeService([rx, tx]);
  }

  late final _FakeCharacteristic rx;
  late final _FakeCharacteristic tx;
  late final _FakeService service;
  final StreamController<BluetoothConnectionState> _states =
      StreamController.broadcast();
  bool connected = false;
  bool autoConnectRequested = false;
  bool failNextConnect = false;
  Completer<void>? passiveConnectGate;
  int disconnectCalls = 0;

  @override
  DeviceIdentifier get remoteId => DeviceIdentifier('AA:BB:CC:DD:EE:FF');

  @override
  bool get isConnected => connected;

  @override
  bool get isAutoConnectEnabled => autoConnectRequested;

  @override
  Stream<BluetoothConnectionState> get connectionState => _states.stream;

  @override
  Future<void> connect({
    required License license,
    Duration timeout = const Duration(seconds: 35),
    int? mtu = 512,
    bool autoConnect = false,
  }) async {
    if (failNextConnect) {
      failNextConnect = false;
      throw StateError('connect failed');
    }
    if (autoConnect) {
      autoConnectRequested = true;
      if (passiveConnectGate != null) await passiveConnectGate!.future;
      if (!autoConnectRequested) return;
      connected = true;
      _states.add(BluetoothConnectionState.connected);
      return;
    }
    autoConnectRequested = false;
    connected = true;
    _states.add(BluetoothConnectionState.connected);
  }

  @override
  Future<void> disconnect({
    int timeout = 35,
    bool queue = true,
    int androidDelay = 2000,
  }) async {
    disconnectCalls++;
    connected = false;
    autoConnectRequested = false;
    _states.add(BluetoothConnectionState.disconnected);
  }

  @override
  Future<int> requestMtu(int desiredMtu,
          {double predelay = 0.35, int timeout = 15}) async =>
      desiredMtu;

  @override
  Future<List<BluetoothService>> discoverServices(
          {bool subscribeToServicesChanged = true, int timeout = 15}) async =>
      [service];

  void simulateDrop() {
    connected = false;
    _states.add(BluetoothConnectionState.disconnected);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Uint8List _frame(List<int> bytes) => Uint8List.fromList(bytes);

void main() {
  test('passive connect arms, completes the handshake and survives a stop race',
      () async {
    final device = _FakeDevice();
    final link = BleDeviceLink(device: device);
    var states = <LinkState>[];
    final sub = link.state.listen(states.add);

    device.passiveConnectGate = Completer<void>();
    final arming = link.startPassiveConnect();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(device.autoConnectRequested, isTrue);

    // A stop races the pending OS request: the late completion must not
    // leave an armed link behind.
    await link.stopPassiveConnect();
    device.passiveConnectGate!.complete();
    await arming;
    expect(link.currentState, LinkState.disconnected);

    // A normal passive completion performs the NUS handshake and transitions
    // to connected through the now-active observer.
    device.passiveConnectGate = null;
    final arming2 = link.startPassiveConnect();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(device.autoConnectRequested, isTrue);
    // The fake completed connect and emitted connected while arming.
    await arming2;
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(link.currentState, LinkState.connected);
    expect(device.tx.notifyCalls, greaterThanOrEqualTo(1));

    // A write failure moves the link to disconnected instead of leaving a
    // stale connected state that would skip waiting for recovery.
    device.rx.writeError = StateError('writer gone');
    await expectLater(
      link.setRadioParams(const RadioParams(
        frequencyHz: 910525000,
        bandwidthHz: 125000,
        spreadingFactor: 7,
        codingRate: 5,
      )),
      throwsA(isA<DeviceCommandError>()
          .having((e) => e.kind, 'kind', DeviceCommandErrorKind.disconnected)),
    );
    expect(link.currentState, LinkState.disconnected);

    // An unexpected drop is surfaced on the state stream.
    device.passiveConnectGate = Completer<void>();
    final arming3 = link.startPassiveConnect();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    device.passiveConnectGate!.complete();
    await arming3;
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(link.currentState, LinkState.connected);
    device.simulateDrop();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(link.currentState, LinkState.disconnected);
    expect(states, contains(LinkState.disconnected));

    // A failed passive arm unwinds to disconnected and rethrows.
    device.failNextConnect = true;
    await expectLater(link.startPassiveConnect(), throwsA(isA<StateError>()));
    expect(link.currentState, LinkState.disconnected);
    await sub.cancel();
  });

  test('active connect writes and delivers frames through the fake handler',
      () async {
    final device = _FakeDevice();
    final link = BleDeviceLink(device: device);
    await link.connect();
    expect(link.currentState, LinkState.connected);
    await link.sendFrame(_frame([1, 2, 3]));
    expect(device.rx.writes.last, [1, 2, 3]);
    await link.disconnect();
    expect(link.currentState, LinkState.disconnected);
  });
}
