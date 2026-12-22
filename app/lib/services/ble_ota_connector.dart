import 'dart:async';
import 'dart:io';

import 'package:ble_ota_core/ble_ota_core.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';

/// User-facing error while finding or connecting to the repeater's BLE OTA
/// service. The transfer screen shows [friendly] instead of a raw GATT error.
class BleOtaConnectionException implements Exception {
  const BleOtaConnectionException(this.friendly);

  final String friendly;

  @override
  String toString() => 'BleOtaConnectionException: $friendly';
}

/// True when [reply] is the `OK - mac: ...` reply from `start ota` on an
/// nRF52 OTA build.
bool isBleOtaStartReply(String reply) => reply.trim().startsWith('OK - mac:');

/// Parse the repeater MAC out of the `start ota` reply when present.
String? bleOtaMacFromStartReply(String reply) {
  final match =
      RegExp(r'OK - mac:\s*([0-9A-Fa-f:]{17})').firstMatch(reply.trim());
  return match?.group(1)?.toUpperCase();
}

/// The name to show for a scanned peripheral: the advertised name first, then
/// the platform name, then the device id.
String bleOtaDisplayName(
    String advertisedName, String platformName, String deviceId) {
  final advertised = advertisedName.trim();
  if (advertised.isNotEmpty) return advertised;
  final platform = platformName.trim();
  return platform.isNotEmpty ? platform : deviceId;
}

/// A candidate peripheral advertising the BLE OTA service.
class BleOtaDiscoveredDevice {
  const BleOtaDiscoveredDevice({
    required this.id,
    required this.name,
    this.device,
  });

  final String id;
  final String name;
  final BluetoothDevice? device;
}

/// Connects to the repeater's BLE OTA GATT service and returns a session.
/// Tests inject a fake so widget tests never touch platform plugins.
abstract class BleOtaConnector {
  Future<bool> get supported;

  /// Scan for the repeater advertising the OTA service and connect to it.
  /// [mac] is the MAC from the `start ota` reply, preferred when available.
  Future<BleOtaSession> connect({
    String? mac,
    Duration timeout = const Duration(seconds: 30),
  });
}

/// Low-level GATT operations behind [PlatformBleOtaConnector]. A seam so the
/// scan/selection logic and GATT connection can be tested without the plugin.
abstract class BleOtaGattOps {
  Future<void> startScan(Duration timeout);
  Future<void> stopScan();
  Stream<List<BleOtaDiscoveredDevice>> get scanResults;
  Future<BleOtaSession> connect(
    BleOtaDiscoveredDevice device, {
    Duration timeout = const Duration(seconds: 15),
  });
}

/// The app's default BLE OTA connector. On platforms without a
/// `flutter_blue_plus` implementation it reports unsupported and the Radio
/// step hides the method.
class PlatformBleOtaConnector implements BleOtaConnector {
  PlatformBleOtaConnector({
    BleOtaGattOps? ops,
    bool? supported,
    this.macMatchGrace = const Duration(seconds: 2),
  })  : _ops = ops ?? const FlutterBleOtaGattOps(),
        _supported = supported ?? bleOtaPlatformSupported;

  static bool get bleOtaPlatformSupported =>
      Platform.isAndroid ||
      Platform.isIOS ||
      Platform.isMacOS ||
      Platform.isLinux;

  final BleOtaGattOps _ops;
  final bool _supported;

  /// How long to wait for a matching MAC after the first candidate appears
  /// before falling back to that first peripheral.
  final Duration macMatchGrace;

  @override
  Future<bool> get supported async => _supported;

  @override
  Future<BleOtaSession> connect({
    String? mac,
    Duration timeout = const Duration(seconds: 30),
  }) async {
    if (!_supported) {
      throw const BleOtaConnectionException(
          'Bluetooth update is not available on this platform.');
    }
    BleOtaDiscoveredDevice? first;
    BleOtaDiscoveredDevice? chosen;
    Timer? grace;
    final found = Completer<BleOtaDiscoveredDevice?>();
    StreamSubscription<List<BleOtaDiscoveredDevice>>? sub;

    void consider(List<BleOtaDiscoveredDevice> results) {
      for (final device in results) {
        first ??= device;
        if (mac != null && _sameMac(device.id, mac) && !found.isCompleted) {
          found.complete(device);
          return;
        }
      }
      if (mac == null && first != null && !found.isCompleted) {
        found.complete(first);
        return;
      }
      if (mac != null && first != null && grace == null) {
        // Give a matching MAC a short grace window, then fall back to the
        // first peripheral advertising the service.
        grace = Timer(macMatchGrace, () {
          if (!found.isCompleted) found.complete(first);
        });
      }
    }

    try {
      sub = _ops.scanResults.listen(
        consider,
        onError: (Object error, StackTrace stack) {
          if (!found.isCompleted) found.completeError(error, stack);
        },
      );
      await _ops.startScan(timeout);
      chosen = await found.future.timeout(timeout, onTimeout: () => first);
    } catch (e) {
      if (e is BleOtaConnectionException) rethrow;
      throw BleOtaConnectionException(
          'Could not scan for the repeater over Bluetooth: $e');
    } finally {
      grace?.cancel();
      await sub?.cancel();
      try {
        await _ops.stopScan();
      } catch (_) {}
    }

    if (chosen == null) {
      throw const BleOtaConnectionException(
          'No repeater advertising Bluetooth update was found. Keep it nearby '
          'and retry.');
    }
    try {
      return await _ops.connect(chosen);
    } on BleOtaConnectionException {
      rethrow;
    } catch (e) {
      throw BleOtaConnectionException(
          'Could not connect to the repeater over Bluetooth: $e');
    }
  }

  static bool _sameMac(String id, String mac) {
    final a = id.replaceAll(RegExp(r'[^0-9A-Fa-f]'), '').toUpperCase();
    final b = mac.replaceAll(RegExp(r'[^0-9A-Fa-f]'), '').toUpperCase();
    return a.isNotEmpty && a == b;
  }
}

/// Production GATT operations over `flutter_blue_plus`.
class FlutterBleOtaGattOps implements BleOtaGattOps {
  const FlutterBleOtaGattOps();

  @override
  Future<void> startScan(Duration timeout) => FlutterBluePlus.startScan(
        withServices: [Guid(BleOtaUuids.service)],
        timeout: timeout,
      );

  @override
  Future<void> stopScan() => FlutterBluePlus.stopScan();

  @override
  Stream<List<BleOtaDiscoveredDevice>> get scanResults =>
      FlutterBluePlus.scanResults.map((results) => [
            for (final result in results)
              BleOtaDiscoveredDevice(
                id: result.device.remoteId.str,
                name: bleOtaDisplayName(
                  result.advertisementData.advName,
                  result.device.platformName,
                  result.device.remoteId.str,
                ),
                device: result.device,
              ),
          ]);

  @override
  Future<BleOtaSession> connect(
    BleOtaDiscoveredDevice discovered, {
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final device = discovered.device;
    if (device == null) {
      throw const BleOtaConnectionException(
          'The repeater Bluetooth device is not available.');
    }
    try {
      await device.connect(
        license: License.nonprofit,
        timeout: timeout,
      );
    } catch (e) {
      throw BleOtaConnectionException(
          'Could not connect to the repeater over Bluetooth: $e');
    }
    try {
      var mtu = 23;
      try {
        final requested = await device.requestMtu(247);
        if (requested >= 23) mtu = requested;
      } catch (_) {
        try {
          final current = device.mtuNow;
          if (current >= 23) mtu = current;
        } catch (_) {}
      }
      final services = await device.discoverServices();
      BluetoothService? service;
      for (final candidate in services) {
        if (candidate.uuid == Guid(BleOtaUuids.service)) {
          service = candidate;
          break;
        }
      }
      if (service == null) {
        throw const BleOtaConnectionException(
            'The repeater did not expose the Bluetooth update service.');
      }
      BluetoothCharacteristic? request;
      BluetoothCharacteristic? response;
      for (final characteristic in service.characteristics) {
        if (characteristic.uuid == Guid(BleOtaUuids.request)) {
          request = characteristic;
        } else if (characteristic.uuid == Guid(BleOtaUuids.response)) {
          response = characteristic;
        }
      }
      if (request == null || response == null) {
        throw const BleOtaConnectionException(
            'The repeater is missing the Bluetooth update characteristics.');
      }
      final notified = await response.setNotifyValue(true);
      if (!notified) {
        throw const BleOtaConnectionException(
            'The repeater did not enable Bluetooth update notifications.');
      }
      final controller = StreamController<List<int>>.broadcast();
      final notifySub = response.onValueReceived.listen(controller.add);
      StreamSubscription<BluetoothConnectionState>? connSub;
      var closed = false;
      Future<void> close() async {
        if (closed) return;
        closed = true;
        await notifySub.cancel();
        await connSub?.cancel();
        if (!controller.isClosed) await controller.close();
        try {
          await device.disconnect(queue: false);
        } catch (_) {}
      }

      connSub = device.connectionState.listen((state) {
        if (state == BluetoothConnectionState.disconnected &&
            !controller.isClosed) {
          unawaited(controller.close());
        }
      });
      return BleOtaOpsClient(
        transport: _GattBleOtaTransport(
          mtu: mtu,
          onWrite: (chunk) => request!.write(chunk, withoutResponse: false),
          notifications: controller.stream,
          onClose: close,
        ),
      );
    } catch (e) {
      // A failure after connect must not leave the GATT link dangling.
      try {
        await device.disconnect(queue: false);
      } catch (_) {}
      if (e is BleOtaConnectionException) rethrow;
      throw BleOtaConnectionException(
          'Could not prepare the Bluetooth update connection: $e');
    }
  }
}

class _GattBleOtaTransport implements BleOtaTransport {
  _GattBleOtaTransport({
    required this.mtu,
    required this.onWrite,
    required this.notifications,
    required this.onClose,
  });

  @override
  final int mtu;
  final Future<void> Function(List<int>) onWrite;
  @override
  final Stream<List<int>> notifications;
  final Future<void> Function() onClose;

  @override
  Future<void> writeRequest(List<int> chunk) async {
    try {
      await onWrite(chunk);
    } catch (e) {
      throw BleOtaOpsException('Bluetooth write failed: $e');
    }
  }

  @override
  Future<void> close() => onClose();
}
