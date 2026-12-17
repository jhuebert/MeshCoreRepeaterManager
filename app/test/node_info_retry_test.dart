import 'dart:typed_data';

import 'package:device_link/device_link.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_protocol/mesh_protocol.dart';
import 'package:ota_core/ota_core.dart';

import 'package:meshcore_repeater_manager/app_state.dart';
import 'package:meshcore_repeater_manager/services/update_flow.dart';

List<int> _le16(int v) => [v & 0xFF, (v >> 8) & 0xFF];
List<int> _le32(int v) =>
    [v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF, (v >> 24) & 0xFF];

/// An OP_INFO report as a fork repeater sends it.
Uint8List _infoReport(int features) {
  final name = Uint8List(32)
    ..setAll(0, 'SenseCap_Solar_repeater_ota'.codeUnits);
  return buildOp(otaOpInfoReport, body: [
    otaWireVersion,
    ..._le32(0xA42B8980),
    ..._le32(798720),
    ..._le16(132),
    ..._le32(features),
    ...name,
    ...List<int>.generate(32, (i) => i),
  ]);
}

/// A connected app whose target answers OP_INFO with [features], except
/// for the transmissions [lost] drops (1-based count of binary requests).
Future<(AppState, FakeDeviceLink)> _app(
    {int features = 0x3f, bool Function(int tx)? lost}) async {
  final link = FakeDeviceLink()..dropPredicate = lost;
  link.binaryRequestHandler = (contact, req, tag) async {
    final report = _infoReport(features);
    final padded = (report.length + 15) & ~15;
    link.simulatePush(Uint8List.fromList([
      pushCodeBinaryResponse,
      0,
      ..._le32(tag),
      ...report,
      ...List<int>.filled(padded - report.length, 0),
    ]));
  };
  await link.connect();
  final app = AppState()
    ..nodeInfoRetryTimeout = const Duration(milliseconds: 200)
    ..tcpLinkFactory = (_, __) => link;
  await app.connectTcp(host: 'companion', port: 5000);
  app.selectTarget(Contact(
    publicKey: Uint8List(32)..[0] = 5,
    name: 'hill',
    advType: advTypeRepeater,
    outPathLen: 0,
    outPath: Uint8List(0),
  ));
  return (app, link);
}

void main() {
  test('two lost answers are retried and the third gets through', () async {
    final (app, link) = await _app(lost: (tx) => tx <= 2);
    await app.ensureComparable();
    expect(app.blockHashSupported, isTrue);
    expect(link.calls.where((c) => c == 'sendBinaryRequest').length, 3);
  });

  test('no answer at all says so, not that the firmware lacks the feature',
      () async {
    final (app, link) = await _app(lost: (_) => true);
    await expectLater(
      app.ensureComparable(),
      throwsA(isA<UpdateFlowException>()
          .having((e) => e.toString(), 'message', contains('No answer'))),
    );
    expect(link.calls.where((c) => c == 'sendBinaryRequest').length,
        AppState.nodeInfoAttempts);
  });

  test('a repeater that answers without block hashing is refused at once',
      () async {
    final (app, link) = await _app(features: otaFeatDelta | otaFeatApply);
    await app.retryNodeInfo(attempts: 1);
    await expectLater(
      app.ensureComparable(),
      throwsA(isA<UpdateFlowException>().having(
          (e) => e.toString(), 'message', contains('does not support'))),
    );
    // Answered once: no pointless retries after that.
    expect(link.calls.where((c) => c == 'sendBinaryRequest').length, 1);
  });
}
