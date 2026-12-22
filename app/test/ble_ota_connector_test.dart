import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:ble_ota_core/ble_ota_core.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meshcore_repeater_manager/services/ble_ota_connector.dart';
import 'package:ota_core/ota_core.dart' as ota_core;

class _FakeSession implements BleOtaSession {
  final List<String> cliCalls = [];
  bool closed = false;

  @override
  Future<String> cli(String subcommand) async {
    cliCalls.add(subcommand);
    return 'OK';
  }

  @override
  Future<String> status() => cli('status');
  @override
  Future<String> stage(
          {required int size,
          required String shaHex,
          required String version}) =>
      cli('stage $size $shaHex $version');
  @override
  Future<String> abort() => cli('abort');
  @override
  Future<ota_core.OtaOpsReply> postOps(List<Uint8List> frames) async =>
      const ota_core.OtaOpsReply(nextExpected: null, status: '');
  @override
  Future<Uint8List> query(Uint8List frame) async =>
      throw const BleOtaOpsException('query not available');
  @override
  Future<void> close() async {
    closed = true;
  }
}

class _FakeGattOps implements BleOtaGattOps {
  final StreamController<List<BleOtaDiscoveredDevice>> _scan =
      StreamController.broadcast();
  List<BleOtaDiscoveredDevice>? emitOnStart;
  Object? scanError;
  Object? streamError;
  Object? connectError;
  BleOtaSession? session;
  int startCalls = 0;
  int stopCalls = 0;
  final List<BleOtaDiscoveredDevice> connected = [];

  @override
  Stream<List<BleOtaDiscoveredDevice>> get scanResults => _scan.stream;

  @override
  Future<void> startScan(Duration timeout) async {
    startCalls++;
    if (scanError != null) throw scanError!;
    if (streamError != null) _scan.addError(streamError!);
    if (emitOnStart != null) _scan.add(emitOnStart!);
  }

  @override
  Future<void> stopScan() async {
    stopCalls++;
  }

  @override
  Future<BleOtaSession> connect(
    BleOtaDiscoveredDevice device, {
    Duration timeout = const Duration(seconds: 15),
  }) async {
    connected.add(device);
    if (connectError != null) throw connectError!;
    return session ?? _FakeSession();
  }
}

class _FakeCharacteristic implements BluetoothCharacteristic {
  _FakeCharacteristic(this.uuid);

  @override
  final Guid uuid;
  final StreamController<List<int>> _values = StreamController.broadcast();
  final List<List<int>> writes = [];
  final List<bool> notifyValues = [];
  bool notifyResult = true;
  Object? writeError;
  void Function(List<int>)? onWrite;

  void emit(List<int> value) {
    if (!_values.isClosed) _values.add(value);
  }

  @override
  Stream<List<int>> get onValueReceived => _values.stream;

  @override
  Future<bool> setNotifyValue(bool notify,
      {int timeout = 15, bool forceIndications = false}) async {
    notifyValues.add(notify);
    if (notifyResult == false) return false;
    return true;
  }

  @override
  Future<void> write(List<int> value,
      {bool withoutResponse = false,
      bool allowLongWrite = false,
      int timeout = 15}) async {
    writes.add(List<int>.from(value));
    if (writeError != null) throw writeError!;
    onWrite?.call(value);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeService implements BluetoothService {
  _FakeService(this.uuid, this.characteristics);

  @override
  final Guid uuid;
  @override
  final List<BluetoothCharacteristic> characteristics;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeGattDevice implements BluetoothDevice {
  _FakeGattDevice({List<BluetoothService>? discovered})
      : discoveredServices = discovered ?? [];

  List<BluetoothService> discoveredServices;
  final StreamController<BluetoothConnectionState> _states =
      StreamController.broadcast();
  final _FakeCharacteristic request =
      _FakeCharacteristic(Guid(BleOtaUuids.request));
  final _FakeCharacteristic response =
      _FakeCharacteristic(Guid(BleOtaUuids.response));
  Object? connectError;
  Object? mtuError;
  Object? discoverError;
  int mtuResult = 247;
  int mtuFallback = 23;
  int connectCalls = 0;
  int disconnectCalls = 0;

  @override
  DeviceIdentifier get remoteId => DeviceIdentifier('AA:BB:CC:DD:EE:FF');

  @override
  Future<void> connect({
    required License license,
    Duration timeout = const Duration(seconds: 35),
    int? mtu = 512,
    bool autoConnect = false,
  }) async {
    connectCalls++;
    if (connectError != null) throw connectError!;
  }

  @override
  Future<void> disconnect({
    int timeout = 35,
    bool queue = true,
    int androidDelay = 2000,
  }) async {
    disconnectCalls++;
    _states.add(BluetoothConnectionState.disconnected);
  }

  @override
  Future<int> requestMtu(int desiredMtu,
      {double predelay = 0.35, int timeout = 15}) async {
    if (mtuError != null) throw mtuError!;
    return mtuResult;
  }

  @override
  int get mtuNow => mtuFallback;

  @override
  Future<List<BluetoothService>> discoverServices(
      {bool subscribeToServicesChanged = true, int timeout = 15}) async {
    if (discoverError != null) throw discoverError!;
    return discoveredServices;
  }

  @override
  Stream<BluetoothConnectionState> get connectionState => _states.stream;

  void simulateDrop() {
    _states.add(BluetoothConnectionState.disconnected);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

BleOtaDiscoveredDevice _device(String id, String name,
        {BluetoothDevice? device}) =>
    BleOtaDiscoveredDevice(id: id, name: name, device: device);

void main() {
  group('start reply parsing', () {
    test('recognizes the OK - mac reply and extracts the MAC', () {
      expect(isBleOtaStartReply('OK - mac: A1:B2:C3:D4:E5:F6'), isTrue);
      expect(isBleOtaStartReply('Err - bad'), isFalse);
      expect(
        bleOtaMacFromStartReply('OK - mac: a1:b2:c3:d4:e5:f6'),
        'A1:B2:C3:D4:E5:F6',
      );
      expect(bleOtaMacFromStartReply('OK'), isNull);
      expect(bleOtaMacFromStartReply('OK - mac: nope'), isNull);
    });

    test('device names prefer advertised then platform then id', () {
      expect(bleOtaDisplayName('RAK4631_OTA', 'ignored', 'AA'), 'RAK4631_OTA');
      expect(bleOtaDisplayName('  ', ' Platform ', 'AA'), 'Platform');
      expect(bleOtaDisplayName('', '  ', 'AA:BB'), 'AA:BB');
      expect(
          const BleOtaConnectionException('nope').toString(), contains('nope'));
    });
  });

  group('PlatformBleOtaConnector', () {
    test('defaults to the host platform and its GATT operations', () async {
      final connector = PlatformBleOtaConnector();
      expect(await connector.supported,
          PlatformBleOtaConnector.bleOtaPlatformSupported);
      expect(
          PlatformBleOtaConnector().macMatchGrace, const Duration(seconds: 2));
    });

    test('is unsupported on platforms without BLE plugin support', () async {
      final connector = PlatformBleOtaConnector(supported: false);
      expect(await connector.supported, isFalse);
      await expectLater(
        connector.connect(),
        throwsA(isA<BleOtaConnectionException>()),
      );
    });

    test('selects the first advertising device when no MAC is known', () async {
      final ops = _FakeGattOps()
        ..emitOnStart = [_device('11:22:33:44:55:66', 'T114_OTA')];
      final session = _FakeSession();
      ops.session = session;
      final connector = PlatformBleOtaConnector(ops: ops, supported: true);

      final result = await connector.connect();
      expect(result, same(session));
      expect(ops.startCalls, 1);
      expect(ops.stopCalls, 1);
      expect(ops.connected.single.id, '11:22:33:44:55:66');
    });

    test('matches the MAC from start ota over another candidate', () async {
      final ops = _FakeGattOps()
        ..emitOnStart = [
          _device('AA:BB:CC:DD:EE:FF', 'other'),
          _device('A1:B2:C3:D4:E5:F6', 'repeater'),
        ];
      final connector = PlatformBleOtaConnector(ops: ops, supported: true);
      await connector.connect(mac: 'a1:b2:c3:d4:e5:f6');
      expect(ops.connected.single.id, 'A1:B2:C3:D4:E5:F6');
    });

    test('falls back to the first candidate after the MAC grace', () async {
      final ops = _FakeGattOps()
        ..emitOnStart = [_device('AA:BB:CC:DD:EE:FF', 'first')];
      final connector = PlatformBleOtaConnector(
        ops: ops,
        supported: true,
        macMatchGrace: const Duration(milliseconds: 10),
      );
      await connector.connect(mac: '11:22:33:44:55:66');
      expect(ops.connected.single.id, 'AA:BB:CC:DD:EE:FF');
    });

    test('reports no candidate after the scan deadline', () async {
      final ops = _FakeGattOps();
      final connector = PlatformBleOtaConnector(ops: ops, supported: true);
      await expectLater(
        connector.connect(timeout: const Duration(milliseconds: 10)),
        throwsA(isA<BleOtaConnectionException>()
            .having((e) => e.friendly, 'friendly', contains('No repeater'))),
      );
      expect(ops.stopCalls, 1);
    });

    test('wraps scan and connect failures as connection errors', () async {
      final scanOps = _FakeGattOps()..scanError = StateError('adapter off');
      final scanning = PlatformBleOtaConnector(ops: scanOps, supported: true);
      await expectLater(
        scanning.connect(timeout: const Duration(milliseconds: 10)),
        throwsA(isA<BleOtaConnectionException>()
            .having((e) => e.friendly, 'friendly', contains('Could not scan'))),
      );

      final connectOps = _FakeGattOps()
        ..emitOnStart = [_device('11:22:33:44:55:66', 'repeater')]
        ..connectError = StateError('gatt refused');
      final connecting =
          PlatformBleOtaConnector(ops: connectOps, supported: true);
      await expectLater(
        connecting.connect(timeout: const Duration(milliseconds: 10)),
        throwsA(isA<BleOtaConnectionException>().having(
            (e) => e.friendly, 'friendly', contains('Could not connect'))),
      );

      final passthrough = _FakeGattOps()
        ..emitOnStart = [_device('11:22:33:44:55:66', 'repeater')]
        ..connectError =
            const BleOtaConnectionException('characteristics missing');
      final passing =
          PlatformBleOtaConnector(ops: passthrough, supported: true);
      await expectLater(
        passing.connect(timeout: const Duration(milliseconds: 10)),
        throwsA(isA<BleOtaConnectionException>().having(
            (e) => e.friendly, 'friendly', contains('characteristics'))),
      );
    });

    test('stream errors surface as connection errors and scan is stopped',
        () async {
      final ops = _FakeGattOps()..scanError = StateError('scan failed');
      final connector = PlatformBleOtaConnector(ops: ops, supported: true);
      await expectLater(
        connector.connect(timeout: const Duration(milliseconds: 5)),
        throwsA(isA<BleOtaConnectionException>()),
      );
      expect(ops.stopCalls, 1);

      final streamOps = _FakeGattOps()..streamError = StateError('adapter');
      final streamConnector =
          PlatformBleOtaConnector(ops: streamOps, supported: true);
      await expectLater(
        streamConnector.connect(timeout: const Duration(milliseconds: 50)),
        throwsA(isA<BleOtaConnectionException>()
            .having((e) => e.friendly, 'friendly', contains('Could not scan'))),
      );
      expect(streamOps.stopCalls, 1);
    });
  });

  group('FlutterBleOtaGattOps', () {
    test('connects, negotiates MTU, enables notify and closes cleanly',
        () async {
      final device = _FakeGattDevice();
      final service = _FakeService(
        Guid(BleOtaUuids.service),
        [device.request, device.response],
      );
      device.discoveredServices = [service];
      final ops = const FlutterBleOtaGattOps();
      final session = await ops.connect(_device(
        'AA:BB:CC:DD:EE:FF',
        'RAK4631_OTA',
        device: device,
      ));
      expect(session, isA<BleOtaOpsClient>());
      expect(device.connectCalls, 1);
      expect(device.response.notifyValues, [true]);

      device.request.onWrite = (chunk) {
        final parsed = parseBleOtaRequestChunk(chunk)!;
        if (parsed.flags & bleOtaFlagEnd != 0) {
          device.response.emit([parsed.seq, 3, ...utf8.encode('OK')]);
        }
      };
      expect(await session.status(), 'OK');
      expect(device.request.writes, hasLength(1));
      expect(device.request.writes.single, [1, 0, 3, ...utf8.encode('status')]);

      await session.close();
      expect(device.disconnectCalls, 1);
      await session.close();
      expect(device.disconnectCalls, 1);
    });

    test('falls back to mtuNow when requestMtu is unavailable', () async {
      final device = _FakeGattDevice()
        ..mtuError = StateError('android only')
        ..mtuFallback = 185;
      device.discoveredServices = [
        _FakeService(
            Guid(BleOtaUuids.service), [device.request, device.response]),
      ];
      final session = await const FlutterBleOtaGattOps().connect(
        _device('AA:BB:CC:DD:EE:FF', 'X', device: device),
      );
      device.request.onWrite = (chunk) {
        final parsed = parseBleOtaRequestChunk(chunk)!;
        if (parsed.flags & bleOtaFlagEnd != 0) {
          device.response.emit([parsed.seq, 3, ...utf8.encode('OK')]);
        }
      };
      await session.cli('x' * 184);
      // At MTU 185 request capacity is 179, so 184 bytes split in two.
      expect(device.request.writes, hasLength(2));
      expect(device.request.writes.first.length, 3 + 179);
      expect(device.request.writes.last[2], bleOtaFlagEnd);
      await session.close();
    });

    test('rejects missing devices, services and characteristics', () async {
      final ops = const FlutterBleOtaGattOps();
      await expectLater(
        ops.connect(_device('AA', 'no device')),
        throwsA(isA<BleOtaConnectionException>()),
      );

      final noService = _FakeGattDevice();
      await expectLater(
        ops.connect(_device('AA', 'x', device: noService)),
        throwsA(isA<BleOtaConnectionException>()
            .having((e) => e.friendly, 'friendly', contains('service'))),
      );
      expect(noService.disconnectCalls, 1);

      final noCharacteristics = _FakeGattDevice();
      noCharacteristics.discoveredServices = [
        _FakeService(Guid(BleOtaUuids.service), [noCharacteristics.request]),
      ];
      await expectLater(
        ops.connect(_device('AA', 'x', device: noCharacteristics)),
        throwsA(isA<BleOtaConnectionException>().having(
            (e) => e.friendly, 'friendly', contains('characteristics'))),
      );
      expect(noCharacteristics.disconnectCalls, 1);
    });

    test('wraps connect refusal, notify refusal and write failures', () async {
      final ops = const FlutterBleOtaGattOps();
      final refused = _FakeGattDevice()..connectError = StateError('refused');
      await expectLater(
        ops.connect(_device('AA', 'x', device: refused)),
        throwsA(isA<BleOtaConnectionException>()
            .having((e) => e.friendly, 'friendly', contains('connect'))),
      );

      final noNotify = _FakeGattDevice();
      noNotify.response.notifyResult = false;
      noNotify.discoveredServices = [
        _FakeService(
            Guid(BleOtaUuids.service), [noNotify.request, noNotify.response]),
      ];
      await expectLater(
        ops.connect(_device('AA', 'x', device: noNotify)),
        throwsA(isA<BleOtaConnectionException>()
            .having((e) => e.friendly, 'friendly', contains('notifications'))),
      );
      expect(noNotify.disconnectCalls, 1);

      final writeFails = _FakeGattDevice();
      writeFails.discoveredServices = [
        _FakeService(Guid(BleOtaUuids.service),
            [writeFails.request, writeFails.response]),
      ];
      final session = await ops.connect(
        _device('AA', 'x', device: writeFails),
      );
      writeFails.request.writeError = StateError('gatt gone');
      await expectLater(
        session.status(),
        throwsA(isA<BleOtaOpsException>().having(
            (e) => e.friendly, 'friendly', contains('Bluetooth write failed'))),
      );
      await session.close();

      final discoveryFails = _FakeGattDevice()
        ..discoverError = StateError('gatt discovery failed');
      await expectLater(
        ops.connect(_device('AA', 'x', device: discoveryFails)),
        throwsA(isA<BleOtaConnectionException>()
            .having((e) => e.friendly, 'friendly', contains('prepare'))),
      );
      expect(discoveryFails.disconnectCalls, 1);
    });

    test('a device disconnect closes the notification stream', () async {
      final device = _FakeGattDevice();
      device.discoveredServices = [
        _FakeService(
            Guid(BleOtaUuids.service), [device.request, device.response]),
      ];
      final session = await const FlutterBleOtaGattOps().connect(
        _device('AA', 'x', device: device),
      );
      final pending = session.status();
      await Future<void>.delayed(Duration.zero);
      device.simulateDrop();
      await expectLater(
        pending,
        throwsA(isA<BleOtaOpsException>()
            .having((e) => e.friendly, 'friendly', contains('closed'))),
      );
      await session.close();
    });
  });
}
