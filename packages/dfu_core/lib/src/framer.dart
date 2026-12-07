import 'dart:typed_data';

/// Thrown for a malformed notification, a refused command, or a failed
/// transfer that no retry could recover. The transfer layer never treats
/// uncertainty as success.
class DfuProtocolException implements Exception {
  const DfuProtocolException(this.message);

  final String message;

  @override
  String toString() => 'DfuProtocolException: $message';
}

/// Thrown when a payload cannot fit the bootloader's object limits.
class DfuSizeException implements Exception {
  const DfuSizeException(this.message);

  final String message;

  @override
  String toString() => 'DfuSizeException: $message';
}

/// Secure DFU control-point opcodes.
abstract class DfuOpcode {
  static const int create = 0x01;
  static const int setPrn = 0x02;
  static const int calcChecksum = 0x03;
  static const int execute = 0x04;
  static const int select = 0x06;
  static const int response = 0x60;
}

/// Secure DFU object types.
abstract class DfuObjectType {
  /// Init packet (`.dat`).
  static const int command = 0x01;

  /// Firmware image (`.bin`).
  static const int data = 0x02;
}

/// Secure DFU result codes.
abstract class DfuResult {
  static const int success = 0x01;
}

/// Nordic DFU BLE UUIDs. The target advertises [targetName]; the host then
/// resolves these GATT characteristics on the DFU service.
abstract class DfuUuids {
  static const String buttonless = '8e400001-f315-4f60-9fb8-838830daea50';
  static const String controlPoint = '8ec90001-f315-4f60-9fb8-838830daea50';
  static const String packet = '8ec90002-f315-4f60-9fb8-838830daea50';

  /// Advertised name of the DFU target.
  static const String targetName = 'DfuTarg';
}

/// `SET_PRN(prn)`: a receipt is sent every [prn] packets. 0 disables them.
List<int> dfuSetPrn(int prn) {
  if (prn < 0 || prn > 0xFFFF) {
    throw ArgumentError.value(prn, 'prn', 'out of range');
  }
  return [DfuOpcode.setPrn, prn & 0xFF, (prn >>> 8) & 0xFF];
}

/// `CREATE(objectType, size)`: selects a fresh object of [size] bytes.
List<int> dfuCreate(int objectType, int size) {
  if (objectType != DfuObjectType.command && objectType != DfuObjectType.data) {
    throw ArgumentError.value(objectType, 'objectType', 'unknown object');
  }
  if (size < 0 || size > 0xFFFFFFFF) {
    throw ArgumentError.value(size, 'size', 'out of range');
  }
  return [
    DfuOpcode.create,
    objectType,
    size & 0xFF,
    (size >>> 8) & 0xFF,
    (size >>> 16) & 0xFF,
    (size >>> 24) & 0xFF,
  ];
}

List<int> dfuCalcChecksum() => [DfuOpcode.calcChecksum];

List<int> dfuExecute() => [DfuOpcode.execute];

/// `SELECT(objectType)`: asks what the bootloader already holds for the
/// object kind.
List<int> dfuSelect(int objectType) {
  if (objectType != DfuObjectType.command && objectType != DfuObjectType.data) {
    throw ArgumentError.value(objectType, 'objectType', 'unknown object');
  }
  return [DfuOpcode.select, objectType];
}

/// One control-point notification: `[0x60][opcode][result][payload...]`.
class DfuResponse {
  const DfuResponse(this.opcode, this.result, this.payload);

  final int opcode;
  final int result;
  final List<int> payload;
}

int _le32At(List<int> bytes, int offset) =>
    bytes[offset] |
    (bytes[offset + 1] << 8) |
    (bytes[offset + 2] << 16) |
    (bytes[offset + 3] << 24);

/// Parse one control-point notification. Throws [DfuProtocolException] on a
/// truncated frame, a non-response opcode, or a non-success result with a
/// descriptive message.
DfuResponse parseDfuResponse(List<int> bytes) {
  if (bytes.length < 3) {
    throw const DfuProtocolException('truncated notification');
  }
  if (bytes[0] != DfuOpcode.response) {
    throw DfuProtocolException('unexpected notification opcode 0x'
        '${bytes[0].toRadixString(16)}');
  }
  final opcode = bytes[1];
  final result = bytes[2];
  if (opcode == DfuOpcode.select && result == DfuResult.success) {
    if (bytes.length < 15) {
      throw const DfuProtocolException('truncated select response');
    }
  } else if (opcode == DfuOpcode.calcChecksum && result == DfuResult.success) {
    if (bytes.length < 11) {
      throw const DfuProtocolException('truncated checksum response');
    }
  }
  return DfuResponse(opcode, result, bytes.sublist(3));
}

void _requireSuccess(DfuResponse response) {
  if (response.result != DfuResult.success) {
    throw DfuProtocolException('refused: result 0x'
        '${response.result.toRadixString(16)}');
  }
}

/// Bytes already stored for one object kind and the largest object the
/// bootloader accepts.
class DfuObjectInfo {
  const DfuObjectInfo({
    required this.maxSize,
    required this.offset,
    required this.crc32,
  });

  final int maxSize;
  final int offset;
  final int crc32;
}

/// `SELECT` success payload: `[max_size][offset][crc32]` (all LE32).
DfuObjectInfo parseSelectResponse(DfuResponse response) {
  _requireSuccess(response);
  if (response.opcode != DfuOpcode.select) {
    throw const DfuProtocolException('checksum response is not a select');
  }
  final payload = response.payload;
  return DfuObjectInfo(
    maxSize: _le32At(payload, 0),
    offset: _le32At(payload, 4),
    crc32: _le32At(payload, 8),
  );
}

/// `CALC_CHECKSUM` success payload: `[offset][crc32]` (all LE32).
DfuObjectInfo parseCalcResponse(DfuResponse response) {
  _requireSuccess(response);
  if (response.opcode != DfuOpcode.calcChecksum) {
    throw const DfuProtocolException('checksum response is not a checksum');
  }
  final payload = response.payload;
  return DfuObjectInfo(
    maxSize: 0,
    offset: _le32At(payload, 0),
    crc32: _le32At(payload, 4),
  );
}

/// True when the response is a successful response to [opcode].
bool isSuccessFor(DfuResponse response, int opcode) =>
    response.opcode == opcode && response.result == DfuResult.success;

/// Little-endian 32-bit write helper shared with the session.
Uint8List le32(int value) => Uint8List.fromList([
      value & 0xFF,
      (value >>> 8) & 0xFF,
      (value >>> 16) & 0xFF,
      (value >>> 24) & 0xFF,
    ]);
