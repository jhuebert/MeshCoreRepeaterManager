import 'dart:typed_data';

import 'package:ota_core/ota_core.dart';

import 'literal_compression.dart';

/// Token markers inside an inflated stream block (firmware `OTA_TOK_*`).
const _tokLit = 0x00;
const _tokPatch = 0xFE;
const _tokCopy = 0xFF;

/// Plan [ops] as block-atomic delta-stream blocks for a node advertising
/// `otaFeatStream`.
///
/// The op stream is tokenized (COPY/LIT, plus PATCH where [base] proves a
/// gap cheaper as an overlay) into plain blocks of at most
/// [otaStreamBlockMax] bytes split at token boundaries, each raw-DEFLATE
/// compressed independently. Block-atomic compression costs ~1% against
/// whole-stream DEFLATE on real image pairs, and it is what lets a paused
/// transfer resume at a block boundary. Stream blocks replace the
/// [CompressedLiteralOp] encoding wholesale, so callers pass uncompressed
/// ops.
///
/// PATCH emission (Tier 1 only, so [base] is required): a literal gap
/// after a COPY is priced as an overlay on the base slice at the preceding
/// copy's shift. Runs of differing bytes (merged across equal gaps of at
/// most 4 bytes, the run-header breakeven) become patch runs; the patch is
/// emitted when its plain token bytes beat the literal token's. Remote
/// (Tier 0) plans pass no base and never emit PATCH.
List<DeltaOp> planStreamOps(List<DeltaOp> ops,
    {Uint8List? base, int windowBits = 15}) {
  final out = <DeltaOp>[];
  final block = BytesBuilder(copy: false);
  var blockLen = 0;

  void put16(int v) => block.add([v & 0xFF, (v >> 8) & 0xFF]);
  void put32(int v) => block
      .add([v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF, (v >> 24) & 0xFF]);

  void flushBlock() {
    if (block.isEmpty) return;
    final plain = block.takeBytes();
    out.add(
        StreamBlockOp(rawDeflate(plain, windowBits: windowBits), plain.length));
    blockLen = 0;
  }

  void ensureRoom(int tokenBytes) {
    if (blockLen > 0 && blockLen + tokenBytes > otaStreamBlockMax) {
      flushBlock();
    }
  }

  void emitCopyToken(int baseOffset, int length) {
    var off = baseOffset;
    var remaining = length;
    while (remaining > 0) {
      final take =
          remaining < otaStreamBlockMax - 7 ? remaining : otaStreamBlockMax - 7;
      ensureRoom(7);
      block.addByte(_tokCopy);
      put32(off);
      put16(take);
      blockLen += 7;
      off += take;
      remaining -= take;
    }
  }

  void emitLitToken(Uint8List data) {
    if (data.isEmpty) return;
    var at = 0;
    while (at < data.length) {
      final room = otaStreamBlockMax - 3;
      final take = data.length - at < room ? data.length - at : room;
      ensureRoom(3 + take);
      block.addByte(_tokLit);
      put16(take);
      block.add(Uint8List.sublistView(data, at, at + take));
      blockLen += 3 + take;
      at += take;
    }
  }

  /// Emit [data] (the target bytes of a literal gap at output position
  /// [outPos]) as PATCH when an overlay on [base] at the preceding copy's
  /// shift is cheaper in plain token bytes. Returns false (having emitted
  /// nothing) when the caller should send it as literals instead.
  bool emitPatchIfCheaper({
    required Uint8List base,
    required Uint8List data,
    required int shift,
    required int outPos,
  }) {
    final baseOff = outPos + shift;
    if (baseOff < 0 ||
        baseOff + data.length > base.length ||
        data.length > 0xFFFF) {
      return false;
    }
    // Differing runs, merged across equal gaps of at most 4 bytes (a new
    // run costs a 4-byte header, so wider gaps stay base bytes).
    final runs = <(int, int)>[];
    var i = 0;
    while (i < data.length) {
      if (base[baseOff + i] == data[i]) {
        i++;
        continue;
      }
      var end = i + 1;
      var lastDiff = i;
      while (end < data.length) {
        if (base[baseOff + end] != data[end]) {
          lastDiff = end;
          end++;
        } else {
          var gap = 0;
          while (end + gap < data.length &&
              base[baseOff + end + gap] == data[end + gap] &&
              gap <= 4) {
            gap++;
          }
          if (end + gap < data.length && gap <= 4) {
            end += gap;
          } else {
            break;
          }
        }
      }
      runs.add((i, lastDiff - i + 1));
      i = lastDiff + 1;
    }
    if (runs.isEmpty) {
      // Identical to the base slice: a plain COPY token does it.
      emitCopyToken(baseOff, data.length);
      return true;
    }
    var patchBytes = 8;
    for (final (_, len) in runs) {
      // A single run that cannot fit any block makes the whole gap a
      // literal; decide before emitting anything.
      if (len > otaStreamBlockMax - 12) return false;
      patchBytes += 4 + len;
    }
    if (patchBytes >= 3 + data.length) return false;

    // Emit PATCH tokens, splitting at run boundaries. Equal bytes between
    // tokens (or after the last run) ride as COPY tokens; the price check
    // above already charged the token headers.
    var posCursor = 0;
    var runIndex = 0;
    while (runIndex < runs.length) {
      final (firstPos, firstLen) = runs[runIndex];
      if (firstPos > posCursor) {
        emitCopyToken(baseOff + posCursor, firstPos - posCursor);
        posCursor = firstPos;
      }
      var tokenBytes = 8;
      var endIndex = runIndex;
      var tokenEnd = posCursor;
      while (endIndex < runs.length) {
        final (pos, len) = runs[endIndex];
        if (tokenBytes + 4 + len > otaStreamBlockMax) break;
        if (pos + len - posCursor > 0xFFFF) break;
        // run_count is a u8 on the wire.
        if (endIndex - runIndex >= 255) break;
        tokenBytes += 4 + len;
        tokenEnd = pos + len;
        endIndex++;
      }
      if (endIndex == runIndex) return false; // unreachable: pre-checked
      ensureRoom(tokenBytes);
      block.addByte(_tokPatch);
      put32(baseOff + posCursor);
      put16(tokenEnd - posCursor);
      block.addByte(endIndex - runIndex);
      for (var r = runIndex; r < endIndex; r++) {
        final (pos, len) = runs[r];
        put16(pos - posCursor);
        put16(len);
        block.add(Uint8List.sublistView(data, pos, pos + len));
      }
      blockLen += tokenBytes;
      posCursor = tokenEnd;
      runIndex = endIndex;
    }
    if (posCursor < data.length) {
      emitCopyToken(baseOff + posCursor, data.length - posCursor);
    }
    return true;
  }

  var outPos = 0;
  int? lastShift;
  for (final op in ops) {
    switch (op) {
      case CopyOp(:final baseOffset, :final length):
        emitCopyToken(baseOffset, length);
        lastShift = baseOffset - outPos;
        outPos += length;
      case LiteralOp(:final data):
        var patched = false;
        final shift = lastShift;
        if (base != null && shift != null) {
          patched = emitPatchIfCheaper(
              base: base, data: data, shift: shift, outPos: outPos);
        }
        if (!patched) emitLitToken(data);
        lastShift = null;
        outPos += data.length;
      case CompressedLiteralOp():
        throw ArgumentError(
            'stream planning takes uncompressed ops; compress after');
      case StreamBlockOp():
        throw ArgumentError('stream planning takes uncompressed ops');
    }
  }
  flushBlock();
  return out;
}
