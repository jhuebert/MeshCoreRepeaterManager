import 'dart:typed_data';

/// Shared framing for the OTA ops transports that carry batches of
/// length-prefixed op frames (WiFi HTTP and BLE GATT). Mirrors
/// `OtaOpsPolicy.h` and `OtaOpsCore.h` in the fork firmware.

const otaOpsMaxBatchBytes = 2048;
const otaOpsMaxFrames = 16;

const _hexDigits = '0123456789abcdef';

/// Lowercase hex for one binary field (query frame or report).
String encodeHexBytes(List<int> bytes) {
  final sb = StringBuffer();
  for (final b in bytes) {
    sb.write(_hexDigits[(b >> 4) & 0x0F]);
    sb.write(_hexDigits[b & 0x0F]);
  }
  return sb.toString();
}

/// Decode a whole hex string. Returns null on odd length or invalid digits.
Uint8List? decodeHexBytes(String hex) {
  if (hex.length.isOdd) return null;
  final out = Uint8List(hex.length ~/ 2);
  int nibble(int c) {
    if (c >= 0x30 && c <= 0x39) return c - 0x30;
    if (c >= 0x61 && c <= 0x66) return c - 0x61 + 10;
    if (c >= 0x41 && c <= 0x46) return c - 0x41 + 10;
    return -1;
  }

  for (var i = 0; i < out.length; i++) {
    final hi = nibble(hex.codeUnitAt(i * 2));
    final lo = nibble(hex.codeUnitAt(i * 2 + 1));
    if (hi < 0 || lo < 0) return null;
    out[i] = (hi << 4) | lo;
  }
  return out;
}

/// Encode one window as the raw batch both ops transports carry: each frame
/// is a uint16 little-endian length prefix followed by the frame bytes.
Uint8List encodeOpsBatchBytes(List<Uint8List> frames) {
  var length = 0;
  for (final frame in frames) {
    length += 2 + frame.length;
  }
  final batch = Uint8List(length);
  var offset = 0;
  for (final frame in frames) {
    batch[offset++] = frame.length & 0xFF;
    batch[offset++] = (frame.length >> 8) & 0xFF;
    batch.setRange(offset, offset + frame.length, frame);
    offset += frame.length;
  }
  return batch;
}

/// The window starting at [start]: whole frames only, up to the firmware's
/// batch and frame-count caps. Returns at least one frame while [start] is in
/// range so a caller always makes progress (one literal frame is far below
/// the batch cap).
List<Uint8List> otaOpsWindow(List<Uint8List> frames, int start) {
  if (start < 0 || start >= frames.length) return const [];
  var end = start;
  var bytes = 0;
  while (end < frames.length && end - start < otaOpsMaxFrames) {
    final next = bytes + 2 + frames[end].length;
    if (next > otaOpsMaxBatchBytes) break;
    bytes = next;
    end++;
  }
  return frames.sublist(start, end == start ? start + 1 : end);
}

/// Parsed ops reply: `next=<n>\n<ota status line>`.
class OtaOpsReply {
  const OtaOpsReply({required this.nextExpected, required this.status});

  /// `next_expected` from the firmware ask after the window, or null when the
  /// node had no live session to report.
  final int? nextExpected;

  /// The `ota status` line from the same reply.
  final String status;
}

/// Parse an ops reply: `next=<n>` first line, status line second.
OtaOpsReply parseOtaOpsReply(String body) {
  final lines = body.trim().split('\n');
  int? next;
  final first = lines.isEmpty ? '' : lines[0].trim();
  final match = RegExp(r'^next=(-?\d+)$').firstMatch(first);
  if (match != null) {
    final value = int.parse(match.group(1)!);
    next = value < 0 ? null : value;
  }
  final status = lines.length > 1 ? lines[1].trim() : '';
  return OtaOpsReply(nextExpected: next, status: status);
}
