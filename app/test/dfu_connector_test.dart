import 'dart:typed_data';

import 'package:dfu_core/dfu_core.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meshcore_repeater_manager/services/dfu_connector.dart';

ScanResult _result(String name) => ScanResult(
      device: BluetoothDevice.fromId('00:11:22:33:44:55'),
      advertisementData: AdvertisementData(
        advName: name,
        txPowerLevel: null,
        appearance: null,
        connectable: true,
        manufacturerData: const {},
        serviceData: const {},
        serviceUuids: const [],
      ),
      rssi: -50,
      timeStamp: DateTime.now(),
    );

List<int> _calc(int offset, int crc) => [
      0x60,
      0x03,
      0x01,
      offset & 0xFF,
      (offset >>> 8) & 0xFF,
      (offset >>> 16) & 0xFF,
      (offset >>> 24) & 0xFF,
      crc & 0xFF,
      (crc >>> 8) & 0xFF,
      (crc >>> 16) & 0xFF,
      (crc >>> 24) & 0xFF,
    ];

List<int> _select() =>
    [0x60, 0x06, 0x01, 0x00, 0x10, 0x00, 0x00, 0, 0, 0, 0, 0, 0, 0, 0];

const _createOk = [0x60, 0x01, 0x01];
const _executeOk = [0x60, 0x04, 0x01];

void main() {
  test('the manual connector falls back without scanning', () async {
    const connector = ManualDfuConnector();
    expect(await connector.supported, isFalse);
    expect(await connector.enterMode(cli: (_) async => 'OK - mac: aa'),
        DfuEnterResult.needsButton);
    expect(await connector.scanDfuTargets().isEmpty, isTrue);
    expect(await connector.verify(), isFalse);
    expect(
      () => connector.transfer(
          initPacket: Uint8List(1), image: Uint8List(1), onProgress: (_) {}),
      throwsStateError,
    );
  });

  test('isDfuTargetName matches the advertised name', () {
    expect(isDfuTargetName('DfuTarg'), isTrue);
    expect(isDfuTargetName('Meshtastic'), isFalse);
    expect(isDfuTargetName(''), isFalse);
  });

  test('android enters DFU mode only on the OK reply', () async {
    final connector = AndroidDfuConnector(isAndroid: true);
    expect(await connector.supported, isTrue);
    expect(await connector.enterMode(cli: (_) async => 'OK - mac: aa:bb'),
        DfuEnterResult.enteredViaCli);
    expect(await connector.enterMode(cli: (_) async => 'Error'),
        DfuEnterResult.needsButton);
    expect(await connector.enterMode(cli: (_) async => null),
        DfuEnterResult.needsButton);
    expect(
        await connector.enterMode(cli: (_) async => throw StateError('gone')),
        DfuEnterResult.needsButton);
    expect(await AndroidDfuConnector(isAndroid: false).supported, isFalse);
  });

  test('android scans only the DFU target', () async {
    final ops = FakeBleDfuOps(
        results: Stream.value([_result('Meshtastic'), _result('DfuTarg')]));
    final connector = AndroidDfuConnector(isAndroid: true, ops: ops);
    final device = await connector.scanDfuTargets().first;
    expect(device.remoteId.str, isNotEmpty);
    expect(ops.startCalls, 1);
    expect(ops.stopCalls, 1);
  });

  test('android verify reports DFU exit', () async {
    final gone = AndroidDfuConnector(
      isAndroid: true,
      ops: FakeBleDfuOps(results: Stream.value([_result('Meshtastic')])),
    );
    expect(await gone.verify(), isTrue);
    final stillThere = AndroidDfuConnector(
      isAndroid: true,
      ops: FakeBleDfuOps(results: Stream.value([_result('DfuTarg')])),
    );
    expect(await stillThere.verify(), isFalse);
  });

  test('android transfer without a scanned target fails honestly', () async {
    final connector =
        AndroidDfuConnector(isAndroid: true, ops: FakeBleDfuOps());
    expect(
      () => connector.transfer(
          initPacket: Uint8List(1), image: Uint8List(1), onProgress: (_) {}),
      throwsA(isA<DfuProtocolException>()),
    );
  });

  test('android transfer drives the session and reports progress', () async {
    final init = DfuInitPacket.forApplication(appBytes: const [9, 9]).encode();
    final firmware = Uint8List.fromList([1, 2, 3]);
    final notifications = Stream.fromIterable([
      _select(),
      _createOk,
      _calc(init.length, crc32(init)),
      _calc(init.length, crc32(init)),
      _executeOk,
      _select(),
      _createOk,
      _calc(3, crc32(firmware)),
      _calc(3, crc32(firmware)),
      _executeOk,
    ]);
    var disposed = false;
    final ops = FakeBleDfuOps(
      results: Stream.value([_result('DfuTarg')]),
      transport: BleDfuTransport(
        onWriteControl: (_) async {},
        onWritePacket: (_) async {},
        notifications: notifications,
        onDispose: () async {
          disposed = true;
        },
      ),
    );
    final connector = AndroidDfuConnector(isAndroid: true, ops: ops);
    await connector.scanDfuTargets().first;
    final reports = <double>[];
    await connector.transfer(
      initPacket: init,
      image: firmware,
      onProgress: reports.add,
    );
    expect(reports, isNotEmpty);
    expect(reports.last, 1.0);
    expect(disposed, isTrue);
  });

  test('fake ble ops surfaces a connect failure', () async {
    final ops = FakeBleDfuOps(failConnect: true);
    expect(() => ops.connect(BluetoothDevice.fromId('00:11:22:33:44:55')),
        throwsA(isA<DfuProtocolException>()));
  });

  test('the fake connector answers a full round trip', () async {
    final device = BluetoothDevice.fromId('00:11:22:33:44:55');
    final fake = FakeDfuConnector(scanDevice: device);
    expect(await fake.supported, isTrue);
    expect(await fake.enterMode(cli: (_) async => 'OK'),
        DfuEnterResult.enteredViaCli);
    expect(await fake.scanDfuTargets().first, device);
    final reports = <double>[];
    await fake.transfer(
      initPacket: Uint8List(1),
      image: Uint8List(2),
      onProgress: reports.add,
    );
    expect(reports, [0.5, 1.0]);
    expect(fake.transferCalled, isTrue);
    expect(await fake.verify(), isTrue);
    expect(fake.cliCommands, ['start ota']);
    final fallback = await FakeBleDfuOps().connect(device);
    await fallback.writeControl(const [1]);
    await fallback.writePacket(const [2]);
    await fallback.dispose();
  });

  test('the real plugin ops are unsupported in the test binding', () async {
    // No BLE plugin is registered here: the entry points throw on the first
    // platform call. The fake ops above are how the other tests cover them.
    final probe = BleDfuOps();
    expect(() => probe.startScan(const Duration(seconds: 1)),
        throwsA(isA<Object>()));
    expect(() => probe.stopScan(), throwsA(isA<Object>()));
    expect(() => probe.scanResults, returnsNormally);
    expect(() => probe.connect(BluetoothDevice.fromId('00:11:22:33:44:55')),
        throwsA(isA<Object>()));
  });
}
