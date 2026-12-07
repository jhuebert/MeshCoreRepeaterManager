// CRC helpers for the Secure DFU wire format: the init packet carries the
// application's CRC-16, and packet receipts carry the transfer's CRC-32.

/// CRC-16/CCITT-FALSE (poly 0x1021, init 0xFFFF), the init packet's
/// firmware checksum.
int crc16CcittFalse(List<int> bytes) {
  var crc = 0xFFFF;
  for (final b in bytes) {
    crc ^= (b & 0xFF) << 8;
    for (var i = 0; i < 8; i++) {
      crc = (crc & 0x8000) != 0
          ? ((crc << 1) ^ 0x1021) & 0xFFFF
          : (crc << 1) & 0xFFFF;
    }
  }
  return crc;
}

// IEEE 802.3 CRC-32 (poly 0xEDB88320), the packet receipt checksum.
final List<int> _crc32Table = _buildCrc32Table();

List<int> _buildCrc32Table() {
  final table = List<int>.filled(256, 0);
  for (var n = 0; n < 256; n++) {
    var c = n;
    for (var k = 0; k < 8; k++) {
      c = (c & 1) != 0 ? 0xEDB88320 ^ (c >>> 1) : c >>> 1;
    }
    table[n] = c & 0xFFFFFFFF;
  }
  return table;
}

/// CRC-32/IEEE of [bytes] as an unsigned 32-bit value.
int crc32(List<int> bytes) {
  var crc = 0xFFFFFFFF;
  for (final b in bytes) {
    crc = _crc32Table[(crc ^ b) & 0xFF] ^ (crc >>> 8);
  }
  return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}
