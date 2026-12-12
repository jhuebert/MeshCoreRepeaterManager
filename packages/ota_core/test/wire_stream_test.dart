import 'dart:typed_data';

import 'package:ota_core/ota_core.dart';
import 'package:test/test.dart';

void main() {
  test('OP_STREAM_CHUNK frame layout mirrors OP_LITERAL_Z', () {
    final frame = buildStreamChunk(
      seq: 7,
      originalLength: 3000,
      compressedTotal: 1300,
      flags: otaLzStart,
      data: Uint8List(124),
    );
    final body = unwrapFrame(frame)!;
    expect(body[2], otaOpStreamChunk);
    expect(body[3] | (body[4] << 8), 7);
    expect(body[5] | (body[6] << 8) | (body[7] << 16) | (body[8] << 24), 3000);
    expect(body[9] | (body[10] << 8), 1300);
    expect(body[11], otaLzStart);
    expect(body.length, 12 + 124);
  });

  test('wireOpsFor chunks stream blocks at the LZ cap with START/END flags',
      () {
    final compressed = Uint8List(300);
    final wire = wireOpsFor(
      [StreamBlockOp(compressed, 4000)],
      lzMaxData: otaLzMaxDataWide,
    );
    // 124 + 124 + 52 data bytes, then OP_END.
    expect(wire.frames, hasLength(4));
    final flags = [for (final f in wire.frames.take(3)) f[11]];
    expect(flags, [otaLzStart, 0, otaLzEnd]);
    // Full frames: magic/op/seq (5) + chunk body (7 + data) + CRC (2).
    expect(wire.frames[0].length, 14 + 124);
    expect(wire.frames[2].length, 14 + 52);
    // The block's plain size counts once, on its START chunk.
    expect(wire.uniqueLiteralBytes, 4000);
  });

  test('feature getters read the SACK and stream bits', () {
    OtaNodeInfo info(int features) => OtaNodeInfo(
          wireVersion: otaWireVersion,
          targetId: 0,
          slotSize: 0,
          maxLiteral: 0,
          features: features,
          runningVersion: '',
          runningSha256: Uint8List(32),
        );
    expect(info(otaFeatSack).supportsSelectiveAck, isTrue);
    expect(info(otaFeatSack).supportsStream, isFalse);
    expect(info(otaFeatStream).supportsStream, isTrue);
    expect(info(otaFeatStream).supportsSelectiveAck, isFalse);
    expect(info(0).supportsStream, isFalse);
  });

  test('the legacy LZ cap splits stream blocks when not advertised', () {
    final wire = wireOpsFor([StreamBlockOp(Uint8List(300), 4000)]);
    expect(wire.frames.first.length, 14 + otaLzMaxData);
  });

  test('stream chunks honour a small literalChunk like compressed ones', () {
    // literalChunk 30 leaves 25 data bytes per LZ-shaped chunk once the
    // body overhead is charged; stream blocks must shrink with it too,
    // or an oversized frame is silently dropped by the companion.
    final wire = wireOpsFor(
      [StreamBlockOp(Uint8List(100), 100)],
      literalChunk: 30,
      lzMaxData: otaLzMaxDataWide,
    );
    final dataLengths = [
      for (final f in wire.frames.take(4)) f.length - 14,
    ];
    expect(dataLengths, everyElement(lessThanOrEqualTo(25)));
    expect(wire.frames, hasLength(5)); // 4 chunks + OP_END
  });
}
