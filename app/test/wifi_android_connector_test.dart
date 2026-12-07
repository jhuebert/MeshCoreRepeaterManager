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
