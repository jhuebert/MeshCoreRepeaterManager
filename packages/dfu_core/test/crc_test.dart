import 'package:dfu_core/dfu_core.dart';
import 'package:test/test.dart';

void main() {
  test('crc16 CCITT-FALSE matches the published check value', () {
    // ASCII "123456789" is the standard check string.
    expect(crc16CcittFalse('123456789'.codeUnits), 0x29B1);
  });

  test('crc32 IEEE matches the published check value', () {
    expect(crc32('123456789'.codeUnits), 0xCBF43926);
  });

  test('crc16 and crc32 of empty input are the seed values', () {
    expect(crc16CcittFalse(const []), 0xFFFF);
    expect(crc32(const []), 0);
  });

  test('crc functions cover every byte', () {
    expect(crc16CcittFalse(const [0xFF]), isNot(0xFFFF));
    expect(crc32(const [0x00]), isNot(0));
    expect(crc32(const [0x01]), isNot(crc32(const [0x02])));
  });
}
