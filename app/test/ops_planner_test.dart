import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:ota_core/ota_core.dart';

import 'package:meshcore_repeater_manager/services/ops_planner.dart';

import 'support.dart';

OtaNodeStatus _caps({int codecs = 0, int? features}) => OtaNodeStatus(
      wireVersion: otaWireVersion,
      targetId: 0x9F19BCD1,
      slotSize: 0x200000,
      maxLiteral: 173,
      features: features ?? (otaFeatDelta | otaFeatApply),
      runningVersion: 'v1.18.0-r4',
      runningSha256: Uint8List(32),
      sessionId: 0,
      state: otaStateIdle,
      error: 0,
      imageSize: 0,
      written: 0,
      nextExpected: 1,
      codecs: codecs,
      extensions: const [],
    );

void main() {
  test('transferGateFeatures prefers fresh features when present', () {
    final info = nodeInfo(features: otaFeatDelta | otaFeatSack);
    expect(transferGateFeatures(null, info), otaFeatDelta | otaFeatSack);
    expect(transferGateFeatures(_caps(features: 0), info),
        otaFeatDelta | otaFeatSack);
    expect(transferGateFeatures(_caps(features: otaFeatStream), info),
        otaFeatStream);
    expect(transferGateFeatures(null, null), isNull);
  });

  test('raw literals when the node advertises no codec', () {
    final data = Uint8List.fromList(List<int>.filled(1024, 0x5A));
    final plan = planOpsWire(
      diffOps: [LiteralOp(data)],
      caps: null,
      info: nodeInfo(),
      localPlan: false,
    );
    expect(plan.usedStream, isFalse);
    expect(plan.compressedLiteralBytes, 0);
    expect(plan.rawLiteralBytes, 1024);
    expect(plan.ops.single, isA<LiteralOp>());
    expect(plan.wireOps.frames.last[2], otaOpEnd);
  });

  test('DEFLATE replaces a compressible literal run', () {
    final data = Uint8List.fromList(List<int>.filled(8192, 0x5A));
    final plan = planOpsWire(
      diffOps: [LiteralOp(data)],
      caps: _caps(codecs: otaCodecDeflate | otaCodecLz124),
      info: nodeInfo(),
      localPlan: false,
      maxLiteral: 173,
    );
    expect(plan.usedStream, isFalse);
    expect(plan.rawLiteralBytes, 8192);
    expect(plan.compressedLiteralBytes, greaterThan(0));
    expect(plan.compressedLiteralBytes, lessThan(8192));
    expect(plan.ops.single, isA<CompressedLiteralOp>());
    expect(plan.wireOps.frames.any((f) => f[2] == otaOpLiteralZ), isTrue);
  });

  test('stream blocks replace LZ encoding when the node advertises stream', () {
    final data = Uint8List.fromList(List<int>.filled(8192, 0x5A));
    final info = nodeInfo(features: otaFeatDelta | otaFeatStream);
    final plan = planOpsWire(
      diffOps: [LiteralOp(data)],
      caps: _caps(
          codecs: otaCodecDeflate, features: otaFeatDelta | otaFeatStream),
      info: info,
      localPlan: true,
      base: Uint8List(0),
    );
    expect(plan.usedStream, isTrue);
    expect(plan.streamBlocks, greaterThan(0));
    expect(plan.streamCompressedBytes, greaterThan(0));
    expect(plan.ops.any((o) => o is StreamBlockOp), isTrue);
    expect(plan.wireOps.frames.any((f) => f[2] == otaOpStreamChunk), isTrue);
  });
}
