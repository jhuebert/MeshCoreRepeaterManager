import 'dart:typed_data';

import 'package:ota_core/ota_core.dart';

import 'literal_compression.dart';
import 'stream_planner.dart';

/// Feature bits a transfer's capability gates should trust: the fresh
/// in-run `ota status` features when they carry any, else the sign-in
/// probe's OP_INFO features. Null means no source answered.
int? transferGateFeatures(OtaNodeStatus? caps, OtaNodeInfo? info) {
  final fresh = caps?.features;
  if (fresh != null && fresh != 0) return fresh;
  return info?.features;
}

/// The encoded op stream and wire frames for one transfer, plus the byte
/// summary the UI and log show.
class OpsWirePlan {
  const OpsWirePlan({
    required this.ops,
    required this.wireOps,
    required this.usedStream,
    required this.rawLiteralBytes,
    required this.compressedLiteralBytes,
    required this.streamBlocks,
    required this.streamCompressedBytes,
  });

  final List<DeltaOp> ops;
  final WireOps wireOps;
  final bool usedStream;
  final int rawLiteralBytes;
  final int compressedLiteralBytes;
  final int streamBlocks;
  final int streamCompressedBytes;
}

/// Turn delta ops into the wire-ready op stream for [caps]/[info]. Shared by
/// the LoRa path and the direct BLE/WiFi ops transports so codec, stream and
/// literal chunk decisions stay identical everywhere.
OpsWirePlan planOpsWire({
  required List<DeltaOp> diffOps,
  required OtaNodeStatus? caps,
  required OtaNodeInfo? info,
  required bool localPlan,
  Uint8List? base,
  int? maxLiteral,
}) {
  final canCompress = supportsDeflate(caps);
  final lzWindowBits = deflateWindowBits(caps);
  final gateFeatures = transferGateFeatures(caps, info);
  final useStream = canCompress &&
      gateFeatures != null &&
      (gateFeatures & otaFeatStream) != 0;
  final ops = useStream
      ? planStreamOps(diffOps,
          base: localPlan ? base : null, windowBits: lzWindowBits)
      : (canCompress
          ? compressLiteralRuns(diffOps,
              minRun: localPlan ? 128 : 2048, windowBits: lzWindowBits)
          : diffOps);
  final wireOps = wireOpsFor(
    ops,
    literalChunk:
        otaLiteralChunkForTransfer(maxLiteral: maxLiteral ?? info?.maxLiteral),
    lzMaxData: caps?.supportsCodec(otaCodecLz124) == true
        ? otaLzMaxDataWide
        : otaLzMaxData,
  );
  final rawLiteral = diffOps
      .whereType<LiteralOp>()
      .fold<int>(0, (sum, op) => sum + op.data.length);
  final compressedLiteral = ops
      .whereType<CompressedLiteralOp>()
      .fold<int>(0, (sum, op) => sum + op.compressed.length);
  final streamBlocks = ops.whereType<StreamBlockOp>().toList();
  final streamCompressedBytes =
      streamBlocks.fold<int>(0, (sum, b) => sum + b.compressed.length);
  return OpsWirePlan(
    ops: ops,
    wireOps: wireOps,
    usedStream: useStream,
    rawLiteralBytes: rawLiteral,
    compressedLiteralBytes: compressedLiteral,
    streamBlocks: streamBlocks.length,
    streamCompressedBytes: streamCompressedBytes,
  );
}
