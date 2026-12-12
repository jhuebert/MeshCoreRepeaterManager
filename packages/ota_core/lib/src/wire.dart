import 'dart:typed_data';

import 'package:crypto/crypto.dart';

// --- wire format (mirrors examples/simple_repeater/OtaUpdate.h) ------------
// The op stream rides inside REQ/RESPONSE datagrams. The app ships each op as
// a CMD_SEND_BINARY_REQ (`[pub_key][REQ_TYPE_OTA][frame_len][op frame]`)
// to the companion, which encrypts it as an ordinary REQ datagram to the
// node; the plaintext is padded by the crypto layer to a 16-byte block, so
// the length byte is what the node uses to slice the frame back out. The
// node answers an OP_ASK with an OP_REPORT inside the RESPONSE, which the
// companion surfaces as PUSH_CODE_BINARY_RESPONSE. Intermediate nodes only
// ever forward ordinary request/response traffic.

const otaMagic0 = 0x4F; // 'O'
const otaMagic1 = 0x54; // 'T'

const otaOpNop = 0x00;
const otaOpStart = 0x01;
const otaOpCopy = 0x02;
const otaOpLiteral = 0x03;
const otaOpEnd = 0x04;
const otaOpAsk = 0x05;
const otaOpReport = 0x06;
const otaOpLiteralZ = 0x0D;
const otaOpAskSack = 0x14;
const otaOpSackReport = 0x15;
const otaOpStreamChunk = 0x16;

/// Delta-stream block limits, mirroring `OTA_STREAM_BLOCK_MAX` /
/// `OTA_STREAM_COMP_CAP` in the firmware: a block is at most 4 KiB of
/// token plaintext, carried as at most 8 KiB compressed.
const otaStreamBlockMax = 4096;
const otaStreamCompCap = 8192;

/// OP_LITERAL_Z body overhead: orig_len(u32) + comp_len(u16) + flags(u8).
const otaLzBodyOverhead = 7;

/// LZ chunk cap of firmware that predates [otaCodecLz124]. A newer node
/// aborts staging on anything larger, so this stays the default.
const otaLzMaxData = 120;

/// Cipher-boundary LZ chunk cap: 124 data bytes lands the REQ plaintext
/// on exactly 144 bytes (the same padding block as 120), so the wider
/// chunk is free airtime-wise. Only for nodes advertising [otaCodecLz124].
const otaLzMaxDataWide = 124;
const otaLzStart = 0x01;
const otaLzEnd = 0x02;

/// Bits 2..4 of `OP_LITERAL_Z.flags` carry a codec id; 0 is raw DEFLATE.
const otaLzCodecShift = 2;
const otaLzCodecMask = 0x1C;

/// Bit in `OP_STATUS_REPORT.codecs`: the node inflates raw DEFLATE streams.
const otaCodecDeflate = 0x01;

/// Bit in `OP_STATUS_REPORT.codecs`: the node accepts LZ chunks up to
/// [otaLzMaxDataWide] (124 B). Older firmware caps at [otaLzMaxData] and
/// aborts staging on a wider chunk.
const otaCodecLz124 = 0x02;

/// Bit in `OP_STATUS_REPORT.codecs`: the node inflates raw DEFLATE with a
/// 4 KiB window only (the vendored uzlib inflater on dual-slot nRF52).
/// Mutually exclusive with [otaCodecDeflate] (32 KiB window): streams for
/// such a node must be encoded with windowBits=12. Older apps check only
/// [otaCodecDeflate], so they keep sending raw literals to these nodes.
const otaCodecDeflate4k = 0x04;

/// `magic(2) + op(1) + seq(2) + body + crc16(2)` for op packets; ASK/REPORT/
/// NOP carry no seq, hence the minimum payload the node accepts.
const otaFrameOverhead = 2 + 1 + 2 + 2;

/// Maximum on-air payload (`MAX_PACKET_PAYLOAD` in the firmware).
const otaMaxPayload = 184;

/// LITERAL data bytes that fit one op packet, counting the two envelope bytes
/// the op rides behind (`REQ_TYPE_OTA`, `frame_len`). This is what the node
/// advertises as `max_literal`.
const otaLiteralChunk = otaMaxPayload - 2 - otaFrameOverhead - 2;

/// The stock companion's transport frame limit (`MAX_FRAME_SIZE` in the
/// firmware's BaseSerialInterface.h), measured after the 3-byte serial header:
/// the command plus its arguments must fit in this.
///
/// The Xiao 1.18 firmware silently drops a longer command — the radio stays
/// alive but nothing is transmitted — so an oversized op is not an error the
/// caller can see, it is a stalled transfer.
const otaStockCompanionFrameLimit = 176;

/// CRC-16/CCITT-FALSE: poly 0x1021, init 0xFFFF, no reflection, no final XOR.
/// Bitwise — identical to the firmware's `crc16_ccitt`.
int crc16CcittFalse(Iterable<int> data) {
  int crc = 0xFFFF;
  for (final byte in data) {
    crc ^= (byte & 0xFF) << 8;
    for (int bit = 0; bit < 8; bit++) {
      crc = (crc & 0x8000) != 0
          ? ((crc << 1) ^ 0x1021) & 0xFFFF
          : (crc << 1) & 0xFFFF;
    }
  }
  return crc;
}

/// Data bytes one OP_LITERAL may carry when the op rides inside a
/// `CMD_SEND_BINARY_REQ` datagram
/// (`[cmd(1)][pub_key(32)][req_data…]` ≤ [frameLimit]).
///
/// `req_data` is `REQ_TYPE_OTA(1) | frame_len(1) | OTA frame`; the OTA frame
/// overhead is 7 and the literal carries a 2-byte length. Everything inside
/// the frame limit travels over the app↔companion hop only; the datagram the
/// companion puts on air is a standard REQ.
/// Raw on-air packet size for an OTA frame carried as REQ data:
/// plaintext is tag(4) + req_type(1) + frame_len(1) + frame, zero-padded by
/// the crypto layer to a 16-byte block; on air it gains the 2-byte MAC, the
/// 1-byte destination and source hashes and the 2-byte header, plus
/// [pathBytes] of direct-route path. This is the size the airtime formula
/// prices, and the padding boundary it creates is what the usable chunk
/// below exploits.
int otaRawPacketBytes(int frameLength, {int pathBytes = 0}) {
  final padded = (((6 + frameLength) + 15) ~/ 16) * 16;
  return padded + 6 + pathBytes;
}

/// Literal data bytes per packet in a real transfer. 132 bytes is the most
/// that fits the envelope, but its plaintext (147 B) pads to a 160-byte
/// block: 129 bytes of data lands plaintext on exactly 144 bytes, the
/// previous padding boundary, so the packet is a full block smaller for
/// three fewer data bytes (one frame in ~34). Measured on the UK slow
/// preset at 1 hop: raw 151 B / 0.882 s vs raw 167 B / 0.964 s per literal
/// packet (-8.5% airtime). The boundary depends only on the plaintext
/// length, so it holds at every hop count and path hash size.
const otaLiteralChunkUsable = 129;

/// The literal chunk a transfer should actually use: the cipher-boundary
/// optimum, capped by what the companion frame allows and by the node's
/// advertised `max_literal` (OP_INFO) when it is sane enough to honour.
int otaLiteralChunkForTransfer({
  int frameLimit = otaStockCompanionFrameLimit,
  int? maxLiteral,
}) {
  final byFrame = otaLiteralChunkForBinaryReq(frameLimit: frameLimit);
  var chunk = byFrame < otaLiteralChunkUsable ? byFrame : otaLiteralChunkUsable;
  // Honour a smaller advertised cap; ignore absurd ones (0 = unknown,
  // and a cap too small to frame an LZ chunk would stall, not shrink).
  if (maxLiteral != null && maxLiteral >= 16 && maxLiteral < chunk) {
    chunk = maxLiteral;
  }
  return chunk;
}

int otaLiteralChunkForBinaryReq(
    {int frameLimit = otaStockCompanionFrameLimit}) {
  final chunk = frameLimit -
      1 - // cmd
      32 - // contact pubkey
      1 - // REQ_TYPE_OTA
      1 - // frame length byte
      otaFrameOverhead - // magic + op + seq + crc
      2; // literal length prefix
  if (chunk < 1) return 1;
  return chunk < otaLiteralChunk ? chunk : otaLiteralChunk;
}

/// Append the wire CRC-16 (little endian) to [payload].
Uint8List appendCrc16(List<int> payload) {
  final crc = crc16CcittFalse(payload);
  return Uint8List.fromList([...payload, crc & 0xFF, (crc >> 8) & 0xFF]);
}

/// Verify a frame's magic and CRC. Returns the frame with the CRC stripped,
/// or null when malformed.
Uint8List? unwrapFrame(List<int> payload) {
  if (payload.length < 5) return null;
  if (payload[0] != otaMagic0 || payload[1] != otaMagic1) return null;
  final n = payload.length;
  final stored = payload[n - 2] | (payload[n - 1] << 8);
  if (crc16CcittFalse(payload.sublist(0, n - 2)) != stored) return null;
  return Uint8List.fromList(payload.sublist(0, n - 2));
}

Uint8List buildOp(int op, {int? seq, List<int> body = const []}) {
  final frame = <int>[otaMagic0, otaMagic1, op];
  if (seq != null) {
    frame.add(seq & 0xFF);
    frame.add((seq >> 8) & 0xFF);
  }
  frame.addAll(body);
  return appendCrc16(frame);
}

/// `OP_START body: size:u32 sha256[32] target:u32 token:u32` (44 bytes).
///
/// The token is four opaque bytes, not a number: the firmware prints them in
/// memory order (`token=%02x%02x%02x%02x` over `token[0..3]`) and compares
/// them with `memcmp`. Writing the parsed integer little-endian would send the
/// bytes reversed and the node would refuse the arm (err=7). Kept as an int
/// for the CLI surface; written big-endian so the four bytes go out exactly as
/// printed.
Uint8List buildStart({
  required int size,
  required List<int> sha256,
  required int targetId,
  required int token,
}) {
  assert(sha256.length == 32);
  final body = Uint8List(44);
  final bd = ByteData.sublistView(body);
  bd.setUint32(0, size, Endian.little);
  body.setRange(4, 36, sha256);
  bd.setUint32(36, targetId, Endian.little);
  bd.setUint32(40, token, Endian.big);
  return buildOp(otaOpStart, seq: 0, body: body);
}

/// `OP_COPY body: base_off:u32 len:u16` (6 bytes).
Uint8List buildCopy(
    {required int seq, required int baseOffset, required int length}) {
  assert(length >= 1 && length <= 0xFFFF);
  final body = Uint8List(6);
  final bd = ByteData.sublistView(body);
  bd.setUint32(0, baseOffset, Endian.little);
  bd.setUint16(4, length, Endian.little);
  return buildOp(otaOpCopy, seq: seq, body: body);
}

/// `OP_LITERAL body: len:u16 data[len]` for one ≤[otaLiteralChunk]-byte chunk.
Uint8List buildLiteralChunk({required int seq, required List<int> data}) {
  assert(data.length <= otaLiteralChunk);
  final body = Uint8List(2 + data.length);
  ByteData.sublistView(body).setUint16(0, data.length, Endian.little);
  body.setRange(2, body.length, data);
  return buildOp(otaOpLiteral, seq: seq, body: body);
}

/// `OP_LITERAL_Z`: one chunk of a raw-DEFLATE stream.
Uint8List buildLiteralZChunk({
  required int seq,
  required int originalLength,
  required int compressedTotal,
  required int flags,
  required List<int> data,
}) {
  assert(data.length <= otaLzMaxDataWide);
  assert(compressedTotal <= 0xFFFF);
  final body = Uint8List(otaLzBodyOverhead + data.length);
  final bd = ByteData.sublistView(body);
  bd.setUint32(0, originalLength, Endian.little);
  bd.setUint16(4, compressedTotal, Endian.little);
  body[6] = flags;
  body.setRange(7, body.length, data);
  return buildOp(otaOpLiteralZ, seq: seq, body: body);
}

/// `OP_END`: no body.
Uint8List buildEnd({required int seq}) => buildOp(otaOpEnd, seq: seq);

/// `OP_STREAM_CHUNK`: one chunk of a block-atomic delta-stream block.
/// Same body layout as `OP_LITERAL_Z` (orig_len:u32 comp_len:u16 flags:u8
/// data), but the inflated block is a token program (COPY 0xFF / PATCH
/// 0xFE / LIT 0x00), not image bytes. Flags reuse the LZ START/END bits
/// and codec field (0 = raw DEFLATE).
Uint8List buildStreamChunk({
  required int seq,
  required int originalLength,
  required int compressedTotal,
  required int flags,
  required List<int> data,
}) {
  assert(data.length <= otaLzMaxDataWide);
  assert(compressedTotal <= 0xFFFF);
  final body = Uint8List(otaLzBodyOverhead + data.length);
  final bd = ByteData.sublistView(body);
  bd.setUint32(0, originalLength, Endian.little);
  bd.setUint16(4, compressedTotal, Endian.little);
  body[6] = flags;
  body.setRange(7, body.length, data);
  return buildOp(otaOpStreamChunk, seq: seq, body: body);
}

/// `OP_ASK`: no body. The OP_REPORT comes back through the stock REQ reply
/// routing (the target's stored out_path for the sender, or a flood when none
/// is known), exactly like a status response — there is no return itinerary
/// to carry.
Uint8List buildAsk() => buildOp(otaOpAsk);

/// `OP_ASK_SACK`: no body. Answered with an `OP_SACK_REPORT` by a node that
/// advertises [otaFeatSack]; a node without it drops the frame unanswered.
Uint8List buildAskSack() => buildOp(otaOpAskSack);

/// The repeater's answer to an ask.
/// `[magic(2)][OP_REPORT][next_expected:u16][crc:u16]`.
const otaReportLen = 7;

/// The answer to `OP_ASK_SACK`.
/// `[magic(2)][OP_SACK_REPORT][next_expected:u16][held:u32][depth:u8][crc:u16]`.
const otaSackReportLen = 12;

class OtaReport {
  const OtaReport(this.nextExpected, {this.held = 0, this.depth = 0});

  /// Next op seq the node expects (START = 0, then 1, 2, ...).
  final int nextExpected;

  /// Selective acks: bit i set means seq `nextExpected + 1 + i` arrived and
  /// is waiting for the gap. Zero in a plain `OP_REPORT`.
  final int held;

  /// How many seqs past [nextExpected] the node can hold; 0 for a plain
  /// report. A seq further out than this was dropped and must be re-sent.
  final int depth;

  bool get selective => depth > 0;

  /// Whether the node already has [seq]: applied, or held past the gap.
  bool has(int seq) {
    if (seq < nextExpected) return true;
    final i = seq - nextExpected - 1;
    return i >= 0 && i < depth && i < 32 && (held >> i) & 1 == 1;
  }
}

/// Parse an `OP_REPORT` frame. Returns null for anything else.
///
/// The RESPONSE plaintext arrives zero-padded by the crypto layer, so only
/// the first 7 bytes carry the frame — after it, only zero padding may
/// follow.
OtaReport? parseReport(List<int> payload) {
  if (payload.length >= otaSackReportLen) {
    final frame = unwrapFrame(payload.sublist(0, otaSackReportLen));
    if (frame != null && frame.length == 3 + 7 && frame[2] == otaOpSackReport) {
      for (var i = otaSackReportLen; i < payload.length; i++) {
        if (payload[i] != 0) return null;
      }
      return OtaReport(frame[3] | (frame[4] << 8),
          held:
              frame[5] | (frame[6] << 8) | (frame[7] << 16) | (frame[8] << 24),
          depth: frame[9]);
    }
  }
  if (payload.length < 7) return null;
  final frame = unwrapFrame(payload.sublist(0, 7));
  if (frame == null) return null;
  if (frame.length != 3 + 2) return null;
  if (frame[2] != otaOpReport) return null;
  for (var i = 7; i < payload.length; i++) {
    if (payload[i] != 0) return null;
  }
  return OtaReport(frame[3] | (frame[4] << 8));
}

/// Trim the crypto layer's zero padding from a RESPONSE payload: the shortest
/// prefix that carries a valid OTA frame (magic + CRC) wins. Padding is 0..15
/// zero bytes, and the frame itself may end in zeros, so the CRC decides.
/// Returns null when no prefix frames.
Uint8List? unpadFrame(List<int> payload) {
  var len = payload.length;
  while (len >= 2) {
    final cand = Uint8List.fromList(payload.sublist(0, len));
    if (len >= 7 && unwrapFrame(cand) != null) return cand;
    if (payload[len - 1] != 0) return null; // dropped a real byte: no frame
    len--;
  }
  return null;
}

/// `PUSH_CODE_BINARY_RESPONSE` (0x8C), emitted by the companion when the
/// target of our `CMD_SEND_BINARY_REQ` answers with a RESPONSE.
///
/// Two record layouts circulate in the field, and this parser accepts both:
///
///   `[8C][00][tag(4)][payload…]`                      tag first
///   `[8C][00][pubkey_prefix(6)][tag(4)][payload…]`    pubkey prefix first
///
/// The pubkey prefix (when present) is the responder's truncated identity —
/// checked against [contactPubKey]. The tag is checked against [askTag] when
/// known (the ask is always the newest in-flight request, so a well-formed
/// report for this contact while an ask is out is the answer either way).
/// Returns the OTA frame with the crypto layer's padding stripped, or null
/// when the push does not parse.
Uint8List? binaryResponseReport(Uint8List frame,
    {required Uint8List contactPubKey, int? askTag, int? exactLength}) {
  if (frame.isEmpty || frame[0] != 0x8C) return null;
  // Candidate frame layouts: tag at 2 (no pubkey prefix) or tag at 8.
  for (final tagAt in [2, 8]) {
    if (frame.length < tagAt + 4 + 7) continue;
    if (tagAt == 8) {
      var prefixOk = true;
      for (var i = 0; i < 6; i++) {
        if (frame[2 + i] != contactPubKey[i]) {
          prefixOk = false;
          break;
        }
      }
      if (!prefixOk) continue;
    }
    final tag = frame[tagAt] |
        (frame[tagAt + 1] << 8) |
        (frame[tagAt + 2] << 16) |
        (frame[tagAt + 3] << 24);
    if (askTag != null && tag != askTag) continue;
    // The tag-at-2 layout is ambiguous (the first four bytes of a pubkey
    // prefix would read as a tag), so the payload must frame before we
    // accept it; otherwise fall through to the pubkey-prefix layout.
    final payload = frame.sublist(tagAt + 4);
    // When the caller knows the report's exact length (the OTA hash report is
    // fixed by its range count), slice it directly. CRC-based unpadding can
    // otherwise mistake zero padding for a frame whose CRC is 0x0000.
    Uint8List? report;
    if (exactLength != null) {
      if (payload.length >= exactLength &&
          unwrapFrame(payload.sublist(0, exactLength)) != null) {
        report = Uint8List.fromList(payload.sublist(0, exactLength));
      }
    } else {
      report = unpadFrame(payload);
    }
    if (report == null) continue;
    return report;
  }
  return null;
}

/// `PUSH_CODE_BINARY_RESPONSE` (0x8C), emitted by the companion when the
/// target of our `CMD_SEND_BINARY_REQ` answers with a RESPONSE.
///
/// Verifies the companion record layout (pubkey prefix when present, and the
/// tag when known) and parses the OP_REPORT inside. Returns the report when
/// the push parses, else null.
OtaReport? parseBinaryResponse(Uint8List frame,
    {required Uint8List contactPubKey, int? askTag, int? exactLength}) {
  final payload = binaryResponseReport(frame,
      contactPubKey: contactPubKey, askTag: askTag, exactLength: exactLength);
  if (payload == null) return null;
  return parseReport(payload);
}

/// `targetIdForEnvironment` for a build environment: `sha256(pio_env)[0..3]`
/// little endian as a 32-bit int. The release asset names carry the same
/// env id; a node rejects OP_STARTs whose target does not match its own.
int targetIdForEnvironment(String pioEnv) {
  final digest = sha256.convert(pioEnv.codeUnits).bytes;
  return digest[0] | (digest[1] << 8) | (digest[2] << 16) | (digest[3] << 24);
}
