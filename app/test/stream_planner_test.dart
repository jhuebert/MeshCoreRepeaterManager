import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:meshcore_repeater_manager/services/stream_planner.dart';
import 'package:ota_core/ota_core.dart';

/// Decode stream blocks and apply their tokens to [base], returning the
/// reassembled image and the token kinds seen, in order.
({Uint8List image, List<int> tokens}) _applyStream(
    Uint8List base, List<DeltaOp> ops) {
  final out = BytesBuilder(copy: false);
  final tokens = <int>[];
  int u16(Uint8List p, int at) => p[at] | (p[at + 1] << 8);
  int u32(Uint8List p, int at) =>
      p[at] | (p[at + 1] << 8) | (p[at + 2] << 16) | (p[at + 3] << 24);
  for (final op in ops) {
    expect(op, isA<StreamBlockOp>());
    final block = op as StreamBlockOp;
    final plain =
        Uint8List.fromList(ZLibCodec(raw: true).decode(block.compressed));
    expect(plain.length, block.originalLength);
    expect(plain.length, lessThanOrEqualTo(otaStreamBlockMax));
    var at = 0;
    while (at < plain.length) {
      final tok = plain[at];
      tokens.add(tok);
      if (tok == 0xFF) {
        out.add(Uint8List.sublistView(
            base, u32(plain, at + 1), u32(plain, at + 1) + u16(plain, at + 5)));
        at += 7;
      } else if (tok == 0xFE) {
        final off = u32(plain, at + 1);
        final len = u16(plain, at + 5);
        final rc = plain[at + 7];
        var rat = at + 8;
        var cursor = 0;
        for (var r = 0; r < rc; r++) {
          final pos = u16(plain, rat);
          final rlen = u16(plain, rat + 2);
          if (pos > cursor) {
            out.add(Uint8List.sublistView(base, off + cursor, off + pos));
          }
          out.add(Uint8List.sublistView(plain, rat + 4, rat + 4 + rlen));
          cursor = pos + rlen;
          rat += 4 + rlen;
        }
        if (cursor < len) {
          out.add(Uint8List.sublistView(base, off + cursor, off + len));
        }
        at = rat;
      } else if (tok == 0x00) {
        final len = u16(plain, at + 1);
        out.add(Uint8List.sublistView(plain, at + 3, at + 3 + len));
        at += 3 + len;
      } else {
        fail('unknown token $tok');
      }
    }
  }
  return (image: out.takeBytes(), tokens: tokens);
}

void main() {
  final base =
      Uint8List.fromList(List<int>.generate(8192, (i) => (i * 37 + 11) & 0xFF));

  test('COPY/LIT ops round-trip through stream blocks', () {
    final target = Uint8List.fromList([
      ...base.sublist(100, 2100),
      1,
      2,
      3,
      4,
      5,
      6,
      7,
      8,
      ...base.sublist(3000, 5000),
    ]);
    final ops = computeDelta(base, target).ops;
    final planned = planStreamOps(ops, base: base);
    final applied = _applyStream(base, planned);
    expect(applied.image, target);
  });

  test('a mostly-matching gap emits PATCH (Tier 1)', () {
    final gap = Uint8List.fromList(base.sublist(2000, 2100));
    gap[10] = 1;
    gap[11] = 2;
    gap[50] = 9;
    final target = Uint8List.fromList([
      ...base.sublist(1000, 2000),
      ...gap,
      ...base.sublist(2100, 4000),
    ]);
    // Hand-built ops with the gap as one literal (a coarser planner's
    // shape): at the preceding copy's shift the gap is 97 base bytes and
    // 3 patched bytes, so PATCH must win.
    final ops = [
      CopyOp(1000, 1000),
      LiteralOp(gap),
      CopyOp(2100, 1900),
    ];
    final planned = planStreamOps(ops, base: base);
    final applied = _applyStream(base, planned);
    expect(applied.image, target);
    expect(applied.tokens, contains(0xFE),
        reason: 'the gap is cheaper as a patch than as 100 literal bytes');
  });

  test('without a base, no PATCH is emitted (Tier 0)', () {
    final gap = Uint8List.fromList(base.sublist(2000, 2100));
    gap[10] = 1;
    final ops = [
      CopyOp(1000, 1000),
      LiteralOp(gap),
      CopyOp(2100, 1900),
    ];
    final planned = planStreamOps(ops);
    final applied = _applyStream(base, planned);
    expect(applied.tokens, isNot(contains(0xFE)));
    expect(applied.image.length, 3000);
  });

  test('large literals split into blocks of at most 4 KiB plain', () {
    final big = Uint8List.fromList(
        List<int>.generate(20000, (i) => (i * 31 + 7) & 0xFF));
    final planned = planStreamOps([LiteralOp(big)]);
    expect(planned.length, greaterThan(1));
    for (final op in planned.whereType<StreamBlockOp>()) {
      expect(op.originalLength, lessThanOrEqualTo(otaStreamBlockMax));
    }
    final applied = _applyStream(Uint8List(0), planned);
    expect(applied.image, big);
  });

  test('a gap with more than 255 patch runs splits run_count safely', () {
    // A diff spike every 16 bytes over 6000 bytes: ~375 runs, more than the
    // u8 run_count field holds in one token.
    final gap = Uint8List.fromList(base.sublist(1000, 7000));
    for (var i = 0; i < gap.length; i += 16) {
      gap[i] ^= 0xFF;
    }
    final ops = [
      CopyOp(0, 1000),
      LiteralOp(gap),
      CopyOp(7000, 1192),
    ];
    final planned = planStreamOps(ops, base: base);
    final applied = _applyStream(base, planned);
    expect(applied.tokens, contains(0xFE));
    expect(applied.image.sublist(1000, 7000), gap);
    expect(applied.image.length, 8192);
  });

  test('pre-compressed ops are refused', () {
    expect(
      () => planStreamOps([
        CompressedLiteralOp(Uint8List.fromList([1, 2]), 16)
      ]),
      throwsArgumentError,
    );
  });

  test('empty op stream plans to nothing', () {
    expect(planStreamOps(const []), isEmpty);
  });
}
