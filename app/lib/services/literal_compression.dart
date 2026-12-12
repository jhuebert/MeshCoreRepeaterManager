import 'dart:io';
import 'dart:typed_data';

import 'package:ota_core/ota_core.dart';

/// Deflate runs of new bytes with the highest compression level. The node only
/// needs a decompressor (ROM miniz on ESP32), so this side does the expensive
/// work. GZipCodec wraps raw DEFLATE in a 10-byte header and 8-byte trailer;
/// the node consumes the raw stream only.
const _gzipHeader = 10;
const _gzipTrailer = 8;

final constGzip = GZipCodec(level: 9);

/// OP_LITERAL_Z carries comp_len as a u16. A single stream longer than this
/// wraps on the wire and the node rejects it, so runs are split into streams
/// that each fit the field.
const maxCompressedStream = 65535;

/// Whether the node advertises a DEFLATE decompressor, at either window
/// size. Unknown capabilities (a lost `OP_STATUS` reply) mean no
/// compression: raw literals are accepted by every node, while a
/// compressed stream is refused by a node without an inflater. Dual-slot
/// nRF52 builds advertise only the 4 KiB-window bit (vendored uzlib);
/// QSPI nRF52 builds advertise no codec and stay on raw literals.
bool supportsDeflate(OtaNodeStatus? caps) =>
    caps != null &&
    (caps.supportsCodec(otaCodecDeflate) ||
        caps.supportsCodec(otaCodecDeflate4k));

/// The DEFLATE window to encode for this node: 12 (4 KiB) for a node that
/// advertises only the small-window codec, 15 (32 KiB) otherwise. A node
/// with the full-window bit keeps the better ratio; anything unknown
/// never gets a compressed stream, so the default is unreachable there.
int deflateWindowBits(OtaNodeStatus? caps) =>
    caps != null && caps.supportsCodec(otaCodecDeflate4k) ? 12 : 15;

Uint8List rawDeflate(List<int> bytes, {int windowBits = 15}) {
  if (bytes.isEmpty) return Uint8List(0);
  final codec = windowBits == 15
      ? constGzip
      : GZipCodec(level: 9, windowBits: windowBits);
  final gz = codec.encode(bytes);
  assert(gz.length > _gzipHeader + _gzipTrailer);
  assert(gz[0] == 0x1F && gz[1] == 0x8B && gz[3] == 0);
  return Uint8List.fromList(gz.sublist(_gzipHeader, gz.length - _gzipTrailer));
}

/// Replace consecutive [LiteralOp]s with one [CompressedLiteralOp] when that
/// actually saves bytes. COPY ops are left alone — they already reuse bytes
/// from the node's running image and compressing them would only add cost.
List<DeltaOp> compressLiteralRuns(List<DeltaOp> ops,
    {int minRun = 2048, int windowBits = 15}) {
  final out = <DeltaOp>[];
  var run = <Uint8List>[];
  var runLength = 0;

  void flushRun() {
    if (run.isEmpty) return;
    final original = run;
    run = <Uint8List>[];
    final total = runLength;
    runLength = 0;
    if (total < minRun) {
      out.addAll(original.map((data) => LiteralOp(data)));
      return;
    }
    final builder = BytesBuilder(copy: false);
    for (final chunk in original) {
      builder.add(chunk);
    }
    final flat = builder.takeBytes();
    // Cap each input piece at the wire's u16 comp_len. A piece that fits also
    // compresses to at most that many bytes (we only compress when it shrinks),
    // so every emitted stream is representable.
    var at = 0;
    while (at < flat.length) {
      final end = at + maxCompressedStream > flat.length
          ? flat.length
          : at + maxCompressedStream;
      final piece = Uint8List.sublistView(flat, at, end);
      final compressed = rawDeflate(piece, windowBits: windowBits);
      // The wire needs a 7-byte header per stream plus framing; don't pay for
      // a compressed stream that is not clearly smaller.
      if (compressed.length + 16 < piece.length) {
        out.add(CompressedLiteralOp(compressed, piece.length));
      } else {
        out.add(LiteralOp(piece));
      }
      at = end;
    }
  }

  for (final op in ops) {
    if (op is LiteralOp) {
      run.add(op.data);
      runLength += op.data.length;
    } else {
      flushRun();
      out.add(op);
    }
  }
  flushRun();
  return out;
}
