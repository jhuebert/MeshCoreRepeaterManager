import 'dart:typed_data';

import 'package:ota_core/ota_core.dart';

/// BLE OTA ops GATT service and characteristic UUIDs. Mirrors
/// `BleOtaOpsPolicy.h` in the fork firmware.
class BleOtaUuids {
  static const service = '4f544f00-424c-454f-5441-000000000001';
  static const request = '4f544f00-424c-454f-5441-000000000002';
  static const response = '4f544f00-424c-454f-5441-000000000003';
}

/// Request chunk header: `[cmd][seq][flags]`.
const bleOtaRequestHeaderLen = 3;

/// Response chunk header: `[seq][flags]`.
const bleOtaResponseHeaderLen = 2;

/// Maximum logical request body, matching the firmware's ops batch cap.
const bleOtaMaxRequestBody = otaOpsMaxBatchBytes;

/// Maximum logical response body (`kMaxResponseBody` in the firmware).
const bleOtaMaxResponseBody = 192;

/// Maximum CLI subcommand body. Matches `MAX_PACKET_PAYLOAD` without pulling
/// Arduino headers into the pure policy.
const bleOtaMaxCliBody = 184;

/// Maximum raw query frame body (one read-only OTA frame). The largest query
/// is an OP_BLOCK_FIND with 12 blocks (114 bytes); the firmware accepts more
/// but a report never exceeds the response cap.
const bleOtaMaxQueryFrame = 192;

/// Firmware idle timeout for an armed BLE OTA session.
const bleOtaIdleTimeout = Duration(milliseconds: 120000);

const bleOtaFlagStart = 0x01;
const bleOtaFlagEnd = 0x02;
const bleOtaFlagMask = bleOtaFlagStart | bleOtaFlagEnd;

const bleOtaCmdCli = 1;
const bleOtaCmdOps = 2;
const bleOtaCmdQuery = 3;

bool bleOtaValidCmd(int cmd) =>
    cmd == bleOtaCmdCli || cmd == bleOtaCmdOps || cmd == bleOtaCmdQuery;

/// Middle chunks carry no start/end bit; only unknown bits are invalid.
bool bleOtaValidFlags(int flags) => flags & ~bleOtaFlagMask == 0;

/// Room for request payload bytes in one ATT write at [attMtu]. The ATT write
/// payload is `mtu - 3` (opcode + handle), minus the 3-byte OTA header.
int bleOtaRequestChunkCapacity(int attMtu) {
  if (attMtu <= 3 + bleOtaRequestHeaderLen) return 0;
  return attMtu - 3 - bleOtaRequestHeaderLen;
}

/// Room for response payload bytes in one notification at [attMtu]. The ATT
/// notification payload is `mtu - 3`, minus the 2-byte OTA header.
int bleOtaResponseChunkCapacity(int attMtu) {
  if (attMtu <= 3 + bleOtaResponseHeaderLen) return 0;
  return attMtu - 3 - bleOtaResponseHeaderLen;
}

int bleOtaChunkFlags({required bool first, required bool last}) =>
    (first ? bleOtaFlagStart : 0) | (last ? bleOtaFlagEnd : 0);

/// Parsed request chunk header with its payload bytes.
class BleOtaRequestChunk {
  const BleOtaRequestChunk({
    required this.cmd,
    required this.seq,
    required this.flags,
    required this.payload,
  });

  final int cmd;
  final int seq;
  final int flags;
  final Uint8List payload;
}

/// Parse a request chunk header. Returns null when the header is short or
/// carries an invalid command/flag bit.
BleOtaRequestChunk? parseBleOtaRequestChunk(List<int> chunk) {
  if (chunk.length < bleOtaRequestHeaderLen) return null;
  final cmd = chunk[0];
  final seq = chunk[1];
  final flags = chunk[2];
  if (!bleOtaValidCmd(cmd) || !bleOtaValidFlags(flags)) return null;
  return BleOtaRequestChunk(
    cmd: cmd,
    seq: seq,
    flags: flags,
    payload: Uint8List.fromList(chunk.sublist(bleOtaRequestHeaderLen)),
  );
}

/// Build one request chunk.
Uint8List buildBleOtaRequestChunk({
  required int cmd,
  required int seq,
  required int flags,
  required List<int> payload,
}) {
  if (!bleOtaValidCmd(cmd)) {
    throw ArgumentError.value(cmd, 'cmd', 'invalid BLE OTA command');
  }
  if (!bleOtaValidFlags(flags)) {
    throw ArgumentError.value(flags, 'flags', 'invalid BLE OTA flags');
  }
  final out = Uint8List(bleOtaRequestHeaderLen + payload.length);
  out[0] = cmd & 0xFF;
  out[1] = seq & 0xFF;
  out[2] = flags;
  out.setRange(bleOtaRequestHeaderLen, out.length, payload);
  return out;
}

/// Split a logical request into ATT chunks for [attMtu].
List<Uint8List> buildBleOtaRequestChunks({
  required int cmd,
  required int seq,
  required List<int> payload,
  required int attMtu,
}) {
  final capacity = bleOtaRequestChunkCapacity(attMtu);
  if (capacity == 0) {
    throw ArgumentError.value(
        attMtu, 'attMtu', 'ATT MTU cannot carry a BLE OTA request header');
  }
  if (payload.isEmpty) {
    return [
      buildBleOtaRequestChunk(
        cmd: cmd,
        seq: seq,
        flags: bleOtaChunkFlags(first: true, last: true),
        payload: const [],
      ),
    ];
  }
  final chunks = <Uint8List>[];
  for (var offset = 0; offset < payload.length; offset += capacity) {
    final end =
        offset + capacity > payload.length ? payload.length : offset + capacity;
    chunks.add(buildBleOtaRequestChunk(
      cmd: cmd,
      seq: seq,
      flags: bleOtaChunkFlags(first: offset == 0, last: end == payload.length),
      payload: payload.sublist(offset, end),
    ));
  }
  return chunks;
}

/// Parsed response notification chunk.
class BleOtaResponseChunk {
  const BleOtaResponseChunk({
    required this.seq,
    required this.flags,
    required this.payload,
  });

  final int seq;
  final int flags;
  final Uint8List payload;
}

/// Parse a response notification chunk. Returns null when the header is short
/// or carries unknown flag bits.
BleOtaResponseChunk? parseBleOtaResponseChunk(List<int> chunk) {
  if (chunk.length < bleOtaResponseHeaderLen) return null;
  final seq = chunk[0];
  final flags = chunk[1];
  if (!bleOtaValidFlags(flags)) return null;
  return BleOtaResponseChunk(
    seq: seq,
    flags: flags,
    payload: Uint8List.fromList(chunk.sublist(bleOtaResponseHeaderLen)),
  );
}
