import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meshcore_repeater_manager/services/wifi_connector.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('Android connector maps channel results', () async {
    const channel = MethodChannel('test/wifi');
    Future<void> fake(String reply) async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async => reply);
    }

    await fake('joined');
    expect(
        await AndroidWifiConnector(channel: channel, isAndroid: true)
            .join('MeshCore-OTA'),
        WifiJoinResult.joined);
    await fake('denied');
    expect(
        await AndroidWifiConnector(channel: channel, isAndroid: true)
            .join('MeshCore-OTA'),
        WifiJoinResult.denied);
    await fake('unavailable');
    expect(
        await AndroidWifiConnector(channel: channel, isAndroid: true)
            .join('MeshCore-OTA'),
        WifiJoinResult.unavailable);
    expect(
        await AndroidWifiConnector(channel: channel, isAndroid: false)
            .join('MeshCore-OTA'),
        WifiJoinResult.unavailable);
    expect(
        await AndroidWifiConnector(channel: channel, isAndroid: true)
            .join('  '),
        WifiJoinResult.unavailable);
  });

  test('Android connector releases the hotspot binding', () async {
    const channel = MethodChannel('test/wifi/leave');
    var calls = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'leave') calls++;
      return null;
    });
    await AndroidWifiConnector(channel: channel, isAndroid: true).leave();
    expect(calls, 1);
    await AndroidWifiConnector(channel: channel, isAndroid: false).leave();
    expect(calls, 1);
    // A channel without the hook and a platform error are both best effort.
    await AndroidWifiConnector(
            channel: const MethodChannel('test/wifi/leave-missing'),
            isAndroid: true)
        .leave();
    const failing = MethodChannel('test/wifi/leave-failing');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(failing, (call) async {
      throw PlatformException(code: 'leave-failed');
    });
    await AndroidWifiConnector(channel: failing, isAndroid: true).leave();
  });

  test('Android connector maps missing plugin and platform errors', () async {
    const channel = MethodChannel('test/wifi/missing');
    expect(
        await AndroidWifiConnector(channel: channel, isAndroid: true)
            .join('MeshCore-OTA'),
        WifiJoinResult.unavailable);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      throw PlatformException(code: 'denied');
    });
    expect(
        await AndroidWifiConnector(channel: channel, isAndroid: true)
            .join('MeshCore-OTA'),
        WifiJoinResult.denied);
  });

  test('Android connector defaults to the host platform', () async {
    final connector = AndroidWifiConnector(channel: MethodChannel('test/wifi'));
    expect(await connector.supported, isFalse);
    expect(await connector.join('MeshCore-OTA'), WifiJoinResult.unavailable);
  });
}
