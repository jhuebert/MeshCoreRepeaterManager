// Per-pair delta report for release tracking (Step 10 gate tool).
//
//   dart run bench/bin/delta_report.dart <base.bin> <target.bin>
//
// Prints, for one (old, new) image pair: the local computeDelta sizes, the
// simulated remote 1 KiB diff (rolling64 index over the base at 4-byte
// alignment, ±32 KiB window — validated byte-exact against the hardware
// compare on the v1.19.0 -> v1.19.0-dev.2 observer pair), the cost-aware
// planned sizes, and modelled bottleneck TX airtime at 1 hop on the UK
// slow preset (SF8/BW62.5/CR5) for each. Trend these per consecutive
// release pair per board in CI/release notes: a regression here is a
// transfer-time regression bought at build time.
import 'dart:io';
import 'dart:typed_data';

import 'package:mesh_protocol/mesh_protocol.dart';
import 'package:ota_core/ota_core.dart';

int _rawSize(int frameLen, int hops) =>
    (((6 + frameLen) + 15) ~/ 16) * 16 + 6 + hops;

double _estTxSecs(List<DeltaOp> ops) {
  final wire = wireOpsFor(ops, literalChunk: otaLiteralChunkForTransfer());
  var micros = 0;
  for (final f in wire.frames) {
    micros += loraTimeOnAirMicros(
        payloadBytes: _rawSize(f.length, 1),
        spreadingFactor: 8,
        bandwidthHz: 62500,
        codingRate: 5);
  }
  return micros / 1e6;
}

/// Simulated remote diff: 1 KiB blocks located by rolling64 anywhere in a
/// ±32 KiB window of the base (4-byte aligned), exactly as
/// `computeRemoteDiff` asks the node to find them.
({int literal, int copy, List<DeltaOp> ops}) _remoteSim(
    Uint8List base, Uint8List target) {
  const block = 1024;
  const window = 32768;
  final index = <int, List<int>>{};
  for (var p = 0; p + block <= base.length; p += 4) {
    (index[rolling64(base, p, block)] ??= []).add(p);
  }
  final ops = <DeltaOp>[];
  var literal = 0, copy = 0;
  var off = 0;
  while (off < target.length) {
    final remaining = target.length - off;
    final len = remaining < block ? remaining : block;
    final l = len < 4 ? len : (len ~/ 4) * 4;
    int? best;
    if (l >= 4) {
      for (final h in index[rolling64(target, off, l)] ?? const <int>[]) {
        if (h + l > base.length) continue;
        if (h < off - window || h > off + l + window) continue;
        if (best == null || (h - off).abs() < (best - off).abs()) best = h;
      }
    }
    if (best != null) {
      ops.add(CopyOp(best, l));
      copy += l;
    } else if (l > 0) {
      ops.add(LiteralOp(Uint8List.sublistView(target, off, off + l)));
      literal += l;
    }
    if (l < len) {
      ops.add(LiteralOp(Uint8List.sublistView(target, off + l, off + len)));
      literal += len - l;
    }
    off += len;
  }
  return (literal: literal, copy: copy, ops: ops);
}

void main(List<String> args) {
  if (args.length != 2) {
    stderr.writeln('usage: delta_report.dart <base.bin> <target.bin>');
    exit(2);
  }
  final base = File(args[0]).readAsBytesSync();
  final target = File(args[1]).readAsBytesSync();
  stdout.writeln('base=${base.length} target=${target.length}');

  final local = computeDelta(base, target);
  stdout.writeln('local(computeDelta): literal=${local.literalBytes} '
      'copy=${local.copyBytes} estTX1hop=${_estTxSecs(local.ops).toStringAsFixed(0)}s');

  final planned = planLocalDelta(base, target);
  stdout.writeln('local(planned):      literal=${planned.literalBytes} '
      'copy=${planned.copyBytes} estTX1hop=${_estTxSecs(planned.ops).toStringAsFixed(0)}s');

  final remote = _remoteSim(base, target);
  stdout.writeln('remote(sim 1KiB):    literal=${remote.literal} '
      'copy=${remote.copy} estTX1hop=${_estTxSecs(remote.ops).toStringAsFixed(0)}s');
}
