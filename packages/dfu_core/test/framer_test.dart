import 'package:dfu_core/dfu_core.dart';
import 'package:test/test.dart';

void main() {
  group('command builders', () {
    test('setPrn encodes little-endian', () {
      expect(dfuSetPrn(1), [0x02, 0x01, 0x00]);
      expect(dfuSetPrn(12), [0x02, 0x0C, 0x00]);
      expect(() => dfuSetPrn(-1), throwsArgumentError);
    });

    test('create encodes type and LE32 size', () {
      expect(dfuCreate(0x01, 0x1234), [
        0x01,
        0x01,
        0x34,
        0x12,
        0x00,
        0x00,
      ]);
      expect(dfuCreate(DfuObjectType.data, 4),
          [0x01, 0x02, 0x04, 0x00, 0x00, 0x00]);
      expect(() => dfuCreate(0x03, 4), throwsArgumentError);
      expect(() => dfuCreate(0x02, -1), throwsArgumentError);
    });

    test('calc and execute are single opcodes', () {
      expect(dfuCalcChecksum(), [0x03]);
      expect(dfuExecute(), [0x04]);
    });

    test('select encodes the object type', () {
      expect(dfuSelect(DfuObjectType.command), [0x06, 0x01]);
      expect(dfuSelect(DfuObjectType.data), [0x06, 0x02]);
      expect(() => dfuSelect(7), throwsArgumentError);
    });
  });

  group('parseDfuResponse', () {
    test('parses a plain success', () {
      final response = parseDfuResponse([0x60, 0x04, 0x01]);
      expect(response.opcode, 0x04);
      expect(response.result, 0x01);
      expect(response.payload, isEmpty);
    });

    test('rejects truncated frames', () {
      expect(() => parseDfuResponse([]), throwsA(isA<DfuProtocolException>()));
      expect(() => parseDfuResponse([0x60, 0x04]),
          throwsA(isA<DfuProtocolException>()));
    });

    test('rejects non-response opcodes', () {
      expect(() => parseDfuResponse([0x61, 0x04, 0x01]),
          throwsA(isA<DfuProtocolException>()));
    });

    test('rejects truncated select and checksum payloads', () {
      expect(() => parseDfuResponse([0x60, 0x06, 0x01, 0x00, 0x00]),
          throwsA(isA<DfuProtocolException>()));
      expect(() => parseDfuResponse([0x60, 0x03, 0x01]),
          throwsA(isA<DfuProtocolException>()));
    });

    test('keeps an error result for the caller to refuse', () {
      final response = parseDfuResponse([0x60, 0x04, 0x0A]);
      expect(response.result, 0x0A);
      expect(() => parseSelectResponse(response),
          throwsA(isA<DfuProtocolException>()));
    });
  });

  group('select and checksum payloads', () {
    test('select parses max size, offset and crc', () {
      final response = parseDfuResponse([
        0x60, 0x06, 0x01,
        0x00, 0x10, 0x00, 0x00, // 0x1000
        0x40, 0x00, 0x00, 0x00, // 0x40
        0x78, 0x56, 0x34, 0x12, // 0x12345678
      ]);
      final info = parseSelectResponse(response);
      expect(info.maxSize, 0x1000);
      expect(info.offset, 0x40);
      expect(info.crc32, 0x12345678);
    });

    test('checksum parses offset and crc', () {
      final response = parseDfuResponse([
        0x60,
        0x03,
        0x01,
        0x40,
        0x00,
        0x00,
        0x00,
        0x78,
        0x56,
        0x34,
        0x12,
      ]);
      final info = parseCalcResponse(response);
      expect(info.offset, 0x40);
      expect(info.crc32, 0x12345678);
    });

    test('select rejects a checksum payload and vice versa', () {
      final checksum = parseDfuResponse([
        0x60,
        0x03,
        0x01,
        0x40,
        0x00,
        0x00,
        0x00,
        0x78,
        0x56,
        0x34,
        0x12,
      ]);
      expect(() => parseSelectResponse(checksum),
          throwsA(isA<DfuProtocolException>()));
      final select = parseDfuResponse([
        0x60,
        0x06,
        0x01,
        0x00,
        0x10,
        0x00,
        0x00,
        0x40,
        0x00,
        0x00,
        0x00,
        0x78,
        0x56,
        0x34,
        0x12,
      ]);
      expect(() => parseCalcResponse(select),
          throwsA(isA<DfuProtocolException>()));
    });

    test('refused results are rejected with the result code', () {
      final refused = parseDfuResponse([0x60, 0x06, 0x03]);
      expect(() => parseSelectResponse(refused),
          throwsA(isA<DfuProtocolException>()));
      expect(isSuccessFor(refused, 0x06), isFalse);
    });
  });
}
