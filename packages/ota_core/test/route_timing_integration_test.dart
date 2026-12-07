import 'dart:async';
import 'dart:typed_data';

import 'package:device_link/device_link.dart';
import 'package:mesh_protocol/mesh_protocol.dart';
import 'package:ota_core/ota_core.dart';
import 'package:test/test.dart';

final testContact = Contact(
  publicKey: Uint8List.fromList(List<int>.generate(32, (i) => i + 1)),
  name: 'tower-1',
  advType: advTypeRepeater,
  outPathLen: -1,
);

List<int> _le16(int v) => [v & 0xFF, (v >> 8) & 0xFF];
List<int> _le32(int v) =>
    [v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF, (v >> 24) & 0xFF];

Uint8List _cannedInfoReport() {
  final body = <int>[
    otaWireVersion,
    ..._le32(0xDEADBEEF),
    ..._le32(0x200000),
    ..._le16(132),
    ..._le32(otaFeatDelta | otaFeatApply),
    ...Uint8List(32),
    ...List<int>.generate(32, (i) => i + 0xA0),
  ];
  return buildOp(otaOpInfoReport, body: body);
}

Uint8List _push(int tag, Uint8List payload) {
  final padded = (payload.length + 15) & ~15;
  return Uint8List.fromList([
    pushCodeBinaryResponse,
    0,
    tag & 0xFF,
    (tag >> 8) & 0xFF,
    (tag >> 16) & 0xFF,
    (tag >> 24) & 0xFF,
    ...payload,
    ...List<int>.filled(padded - payload.length, 0),
  ]);
}

/// EU/UK narrow at 1 hop: the 2 s legacy window expires before the reply.
final ukOneHop = RouteTimingPolicy(
  radioParams: const RadioParams(
    frequencyHz: 869618000,
    bandwidthHz: 62500,
    spreadingFactor: 8,
    codingRate: 8,
  ),
  hops: 1,
);

void main() {
  test('queryNodeInfo waits through a slow reply when given timing', () async {
    final link = FakeDeviceLink(snr: 6.0, rssi: -70);
    link.binaryRequestHandler = (contact, reqData, tag) async {
      // A 1-hop UK reply needs ~2.6 s of airtime; arrive at 300 ms so the
      // test is fast. Schedule the push without awaiting it: send returns
      // at once (the companion queues the datagram) while the reply is
      // still on air, so the query window is what expires without timing.
      unawaited(
        Future<void>.delayed(const Duration(milliseconds: 300), () {
          link.simulatePush(_push(tag, _cannedInfoReport()));
        }),
      );
    };

    // Legacy window (30 ms) expires before the reply.
    final missed = await queryNodeInfo(
      link,
      testContact,
      timeout: const Duration(milliseconds: 30),
    );
    expect(missed, isNull);

    // The UK 1-hop policy stretches the window past the 300 ms reply.
    final found = await queryNodeInfo(
      link,
      testContact,
      timeout: const Duration(milliseconds: 30),
      timing: ukOneHop,
    );
    expect(found, isNotNull);
    expect(found!.targetId, 0xDEADBEEF);
  }, timeout: const Timeout(Duration(seconds: 10)));

  test('companion estTimeoutMs stretches the window', () async {
    // Override the fake to report a firmware estimate: the fake normally
    // returns 0, so wrap sendBinaryRequest behaviour via the handler delay
    // and assert effectiveTimeout itself.
    expect(
      effectiveTimeout(const Duration(milliseconds: 30), 2000),
      const Duration(milliseconds: 2500),
    );
    expect(effectiveTimeout(const Duration(seconds: 5), 2000),
        const Duration(seconds: 5));
  });
}
