import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:ota_core/ota_core.dart';

import 'package:meshcore_repeater_manager/services/literal_compression.dart';

OtaNodeStatus capsWith(int codecs) => OtaNodeStatus(
      wireVersion: otaWireVersion,
      targetId: 0x9F19BCD1,
      slotSize: 0x200000,
      maxLiteral: 173,
      features: otaFeatDelta | otaFeatApply,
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
  group('supportsDeflate', () {
    test('unknown capabilities mean raw literals', () {
      expect(supportsDeflate(null), isFalse);
    });

    test('a node without a codec bit means raw literals', () {
      expect(supportsDeflate(capsWith(0)), isFalse);
    });

    test('an advertised DEFLATE codec allows compression', () {
      expect(supportsDeflate(capsWith(otaCodecDeflate)), isTrue);
    });

    test('a small-window-only codec also allows compression', () {
      // Dual-slot nRF52 (vendored uzlib) advertises only the 4K bit, so
      // older apps see no DEFLATE there and stay raw; this app must
      // recognize the small-window bit on its own.
      expect(
          supportsDeflate(capsWith(otaCodecDeflate4k | otaCodecLz124)), isTrue);
    });
  });

  group('deflateWindowBits', () {
    test('a small-window node gets windowBits 12', () {
      expect(deflateWindowBits(capsWith(otaCodecDeflate4k)), 12);
    });

    test('a full-window node keeps windowBits 15', () {
      expect(deflateWindowBits(capsWith(otaCodecDeflate)), 15);
    });

    test('unknown capabilities default to the full window', () {
      expect(deflateWindowBits(null), 15);
      expect(deflateWindowBits(capsWith(0)), 15);
    });
  });

  test('windowBits 12 cannot use matches beyond the small window', () {
    // A repeat of the first 3000 bytes sits 6000 bytes back: a 32K
    // window encodes it as matches, a 4K window must spell it out.
    var x = 0x12345678;
    int nextByte() {
      x ^= (x << 13) & 0xFFFFFFFF;
      x ^= x >> 17;
      x ^= (x << 5) & 0xFFFFFFFF;
      return x & 0xFF;
    }

    final block =
        Uint8List.fromList(List<int>.generate(6000, (_) => nextByte()));
    final data = Uint8List.fromList([...block, ...block.sublist(0, 3000)]);
    expect(rawDeflate(data).length, lessThan(7000));
    expect(rawDeflate(data, windowBits: 12).length, greaterThan(8000));
  });

  test('a small-window run still compresses', () {
    final data = Uint8List.fromList(List<int>.filled(8192, 0x5A));
    final ops = compressLiteralRuns([LiteralOp(data)], windowBits: 12);
    expect(ops.single, isA<CompressedLiteralOp>());
  });
  test('a compressible literal run becomes one compressed op', () {
    final data = Uint8List.fromList(List<int>.filled(8192, 0x5A));
    final ops = compressLiteralRuns([LiteralOp(data)]);
    expect(ops, hasLength(1));
    expect(ops.single, isA<CompressedLiteralOp>());
    final comp = ops.single as CompressedLiteralOp;
    expect(comp.originalLength, 8192);
    expect(comp.compressed.length, lessThan(100));
  });

  test('incompressible bytes stay literal and copies are untouched', () {
    var x = 0x12345678;
    final data = Uint8List.fromList(List<int>.generate(8192, (_) {
      x ^= (x << 13) & 0xFFFFFFFF;
      x ^= x >> 17;
      x ^= (x << 5) & 0xFFFFFFFF;
      return x & 0xFF;
    }));
    final ops = compressLiteralRuns([
      const CopyOp(32, 128),
      LiteralOp(data),
    ]);
    expect(ops[0], isA<CopyOp>());
    expect(ops[1], isA<LiteralOp>());
    expect((ops[1] as LiteralOp).data, data);
  });

  test('a short run is not compressed', () {
    final ops = compressLiteralRuns([LiteralOp(Uint8List(64))]);
    expect(ops.single, isA<LiteralOp>());
  });

  test('the raw deflate payload has no gzip wrapper', () {
    final raw = rawDeflate(List<int>.filled(1024, 7));
    expect(raw[0], isNot(0x1F));
    expect(raw.length, lessThan(1024));
  });

  test('a very long run is split so every comp_len fits the wire', () {
    // ~1.4 MB of compressible data would produce a stream longer than the
    // wire's u16 comp_len if it were compressed in one shot.
    var x = 0x12345678;
    final data = Uint8List.fromList(List<int>.generate(1429472, (_) {
      x ^= (x << 13) & 0xFFFFFFFF;
      x ^= x >> 17;
      x ^= (x << 5) & 0xFFFFFFFF;
      return x & 0xFF;
    }).map((b) => b & 0x03).toList()); // compressible but large
    final ops = compressLiteralRuns([LiteralOp(data)]);
    expect(ops.length, greaterThan(1));
    final streams = ops.whereType<CompressedLiteralOp>().toList();
    expect(streams, isNotEmpty);
    for (final stream in streams) {
      expect(stream.compressed.length, lessThanOrEqualTo(65535));
    }
    expect(streams.fold<int>(0, (s, o) => s + o.originalLength), data.length);
    // Each stream is independently framed and fits a companion frame.
    final frames = wireOpsFor(ops).frames;
    expect(frames.length, greaterThan(1));
  });
}
