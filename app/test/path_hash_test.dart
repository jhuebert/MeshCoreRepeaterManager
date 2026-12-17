import 'package:device_link/device_link.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_protocol/mesh_protocol.dart';

import 'package:meshcore_repeater_manager/app_state.dart';
import 'package:meshcore_repeater_manager/screens/target_screen.dart';

import 'support.dart';

Future<(AppState, FakeDeviceLink)> _connected(DeviceInfo info) async {
  final link = FakeDeviceLink(deviceInfo_: info);
  await link.connect();
  final app = AppState()..tcpLinkFactory = (_, __) => link;
  await app.connectTcp(host: 'companion', port: 5000);
  return (app, link);
}

void main() {
  test('the companion path hash mode is read on connect', () async {
    final (app, _) = await _connected(const DeviceInfo(pathHashMode: 2));
    expect(app.companionPathHashMode, 2);
  });

  test('a companion that predates the field reports no mode', () async {
    final (app, _) =
        await _connected(const DeviceInfo(firmwareVerCode: 9, pathHashMode: 0));
    expect(app.companionPathHashMode, isNull);
  });

  testWidgets('a 1-byte companion gets a banner that switches it to 3-byte',
      (tester) async {
    late AppState app;
    late FakeDeviceLink link;
    await tester.runAsync(() async {
      (app, link) = await _connected(const DeviceInfo(pathHashMode: 0));
    });
    await tester.pumpWidget(wrap(app, const TargetScreen()));
    await tester.pump();
    expect(find.text('Companion uses 1-byte path hashes'), findsOneWidget);

    await tester.runAsync(() async {
      await tester.tap(find.text('Use 3-byte path hashes'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pump();
    expect(link.pathHashMode, 2);
    expect(app.companionPathHashMode, 2);
    expect(find.text('Companion uses 1-byte path hashes'), findsNothing);
  });

  testWidgets('no banner on a 3-byte companion', (tester) async {
    final app = AppState()..companionPathHashMode = 2;
    await tester.pumpWidget(wrap(app, const TargetScreen()));
    await tester.pump();
    expect(find.text('Companion uses 1-byte path hashes'), findsNothing);
  });
}
