import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dfu_core/dfu_core.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';

/// How the repeater entered DFU mode. The CLI trigger is `start ota`
/// (BLE DFU on nRF52); where the firmware does not expose it, the operator
/// falls back to the button prompt.
enum DfuEnterResult { enteredViaCli, needsButton, failed }

/// A BLE DFU transfer to one nRF52 target.
///
/// The platform split mirrors [WifiConnector]: Android carries the real
/// transfer, iOS and desktop start unsupported with a manual fallback
/// message instead of a silent second transfer.
abstract class DfuConnector {
  Future<bool> get supported;

  /// Trigger DFU mode over the companion link, or report that the button
  /// prompt is needed.
  Future<DfuEnterResult> enterMode(
      {required Future<String?> Function(String command) cli});

  /// Devices advertising the DFU target name.
  Stream<BluetoothDevice> scanDfuTargets();

  /// Transfer [initPacket] then [image] to the scanned target. Throws
  /// [DfuProtocolException] when the bootloader refuses or times out.
  Future<void> transfer({
    required Uint8List initPacket,
    required Uint8List image,
    required void Function(double progress) onProgress,
    bool Function()? shouldCancel,
  });

  /// True once the target no longer advertises DFU mode. Used as a soft
  /// confirmation around the reboot; the real proof is the version read.
  Future<bool> verify();
}

/// Always unsupported. On platforms with no programmatic DFU path the
/// caller shows the manual fallback instead of scanning.
class ManualDfuConnector implements DfuConnector {
  const ManualDfuConnector();

  @override
  Future<bool> get supported async => false;

  @override
  Future<DfuEnterResult> enterMode(
      {required Future<String?> Function(String command) cli}) async {
    return DfuEnterResult.needsButton;
  }

  @override
  Stream<BluetoothDevice> scanDfuTargets() => const Stream.empty();

  @override
  Future<void> transfer({
    required Uint8List initPacket,
    required Uint8List image,
    required void Function(double progress) onProgress,
    bool Function()? shouldCancel,
  }) async {
    throw StateError('DFU is not available on this platform');
  }

  @override
  Future<bool> verify() async => false;
}

/// True when [advName] is the DFU target's advertised name.
bool isDfuTargetName(String advName) => advName.contains(DfuUuids.targetName);

/// Real BLE operations behind [AndroidDfuConnector]. Tests inject
/// [FakeBleDfuOps] so widget tests never touch the plugin.
class BleDfuOps {
  Future<void> startScan(Duration timeout) =>
      FlutterBluePlus.startScan(timeout: timeout);
  Future<void> stopScan() => FlutterBluePlus.stopScan();
  Stream<List<ScanResult>> get scanResults => FlutterBluePlus.scanResults;

  Future<BleDfuTransport> connect(BluetoothDevice device) async {
    await device.connect(timeout: const Duration(seconds: 15));
    try {
      await device.requestMtu(185);
    } catch (_) {}
    final services = await device.discoverServices();
    BluetoothCharacteristic? control;
    BluetoothCharacteristic? packet;
    for (final service in services) {
      for (final characteristic in service.characteristics) {
        if (characteristic.uuid == Guid(DfuUuids.controlPoint)) {
          control = characteristic;
        } else if (characteristic.uuid == Guid(DfuUuids.packet)) {
          packet = characteristic;
        }
      }
    }
    if (control == null || packet == null) {
      throw const DfuProtocolException('DFU characteristics not found');
    }
    await control.setNotifyValue(true);
    final notifications = StreamController<List<int>>.broadcast();
    final subscription = control.onValueReceived.listen(notifications.add);
    return BleDfuTransport(
      onWriteControl: (bytes) =>
          control!.write(Uint8List.fromList(bytes), withoutResponse: false),
      onWritePacket: (bytes) =>
          packet!.write(Uint8List.fromList(bytes), withoutResponse: true),
      notifications: notifications.stream,
      onDispose: () async {
        await subscription.cancel();
        if (!notifications.isClosed) await notifications.close();
      },
    );
  }
}

/// [DfuTransport] over injectable GATT writes. The real writes come from
/// discovered characteristics; tests use in-memory closures.
class BleDfuTransport implements DfuTransport {
  BleDfuTransport({
    required this.onWriteControl,
    required this.onWritePacket,
    required this.notifications,
    this.onDispose,
  });

  final Future<void> Function(List<int> bytes) onWriteControl;
  final Future<void> Function(List<int> bytes) onWritePacket;
  @override
  final Stream<List<int>> notifications;
  final Future<void> Function()? onDispose;

  @override
  Future<void> writeControl(List<int> bytes) => onWriteControl(bytes);

  @override
  Future<void> writePacket(List<int> bytes) => onWritePacket(bytes);

  Future<void> dispose() async {
    await onDispose?.call();
  }
}

/// Android BLE DFU via `flutter_blue_plus`. Scans for `DfuTarg`, connects,
/// and runs the [DfuSession] over the GATT characteristics.
class AndroidDfuConnector implements DfuConnector {
  AndroidDfuConnector({bool? isAndroid, BleDfuOps? ops}) {
    _isAndroid = isAndroid ?? Platform.isAndroid;
    _ops = ops ?? BleDfuOps();
  }

  late final bool _isAndroid;
  late final BleDfuOps _ops;
  BluetoothDevice? _device;

  @override
  Future<bool> get supported async => _isAndroid;

  @override
  Future<DfuEnterResult> enterMode(
      {required Future<String?> Function(String command) cli}) async {
    try {
      final reply = (await cli('start ota'))?.trim() ?? '';
      if (reply.startsWith('OK - mac:')) return DfuEnterResult.enteredViaCli;
    } catch (_) {}
    return DfuEnterResult.needsButton;
  }

  @override
  Stream<BluetoothDevice> scanDfuTargets() async* {
    await _ops.startScan(const Duration(seconds: 30));
    try {
      await for (final results in _ops.scanResults) {
        for (final result in results) {
          if (isDfuTargetName(result.advertisementData.advName)) {
            _device = result.device;
            yield result.device;
          }
        }
      }
    } finally {
      await _ops.stopScan();
    }
  }

  @override
  Future<void> transfer({
    required Uint8List initPacket,
    required Uint8List image,
    required void Function(double progress) onProgress,
    bool Function()? shouldCancel,
  }) async {
    final device = _device;
    if (device == null) {
      throw const DfuProtocolException('no DFU target was scanned');
    }
    final transport = await _ops.connect(device);
    final session = DfuSession(transport: transport);
    session.cancelRequested = shouldCancel?.call() ?? false;
    try {
      await session.transfer(
        initPacket: initPacket,
        firmware: image,
        onProgress: (acknowledged, total) {
          if (total > 0) onProgress(acknowledged / total);
        },
      );
      onProgress(1);
    } finally {
      await transport.dispose();
      try {
        await device.disconnect(queue: false);
      } catch (_) {}
    }
  }

  @override
  Future<bool> verify() async {
    var found = false;
    try {
      await _ops.startScan(const Duration(seconds: 5));
      await for (final results in _ops.scanResults) {
        if (results.any((r) => isDfuTargetName(r.advertisementData.advName))) {
          found = true;
          break;
        }
      }
    } catch (_) {}
    try {
      await _ops.stopScan();
    } catch (_) {}
    return !found;
  }
}

/// Test fake, mirroring [FakeWifiConnector].
class FakeDfuConnector implements DfuConnector {
  FakeDfuConnector({
    this.supportedValue = true,
    this.enterResult = DfuEnterResult.enteredViaCli,
    this.scanDevice,
    this.failTransfer = false,
  });

  bool supportedValue;
  DfuEnterResult enterResult;
  BluetoothDevice? scanDevice;
  bool failTransfer;
  final List<String> cliCommands = [];
  bool transferCalled = false;

  @override
  Future<bool> get supported async => supportedValue;

  @override
  Future<DfuEnterResult> enterMode(
      {required Future<String?> Function(String command) cli}) async {
    cliCommands.add('start ota');
    await cli('start ota');
    return enterResult;
  }

  @override
  Stream<BluetoothDevice> scanDfuTargets() =>
      scanDevice == null ? const Stream.empty() : Stream.value(scanDevice!);

  @override
  Future<void> transfer({
    required Uint8List initPacket,
    required Uint8List image,
    required void Function(double progress) onProgress,
    bool Function()? shouldCancel,
  }) async {
    transferCalled = true;
    if (failTransfer) {
      throw const DfuProtocolException('transfer failed');
    }
    onProgress(0.5);
    onProgress(1);
  }

  @override
  Future<bool> verify() async => true;
}

/// Test fake for the real BLE operations.
class FakeBleDfuOps extends BleDfuOps {
  FakeBleDfuOps({
    Stream<List<ScanResult>>? results,
    this.transport,
    this.failConnect = false,
  }) : results = results ?? const Stream.empty();

  Stream<List<ScanResult>> results;
  BleDfuTransport? transport;
  bool failConnect;
  int startCalls = 0;
  int stopCalls = 0;

  @override
  Future<void> startScan(Duration timeout) async {
    startCalls++;
  }

  @override
  Future<void> stopScan() async {
    stopCalls++;
  }

  @override
  Stream<List<ScanResult>> get scanResults => results;

  @override
  Future<BleDfuTransport> connect(BluetoothDevice device) async {
    if (failConnect) throw const DfuProtocolException('connect failed');
    return transport ??
        BleDfuTransport(
          onWriteControl: (_) async {},
          onWritePacket: (_) async {},
          notifications: const Stream.empty(),
        );
  }
}
