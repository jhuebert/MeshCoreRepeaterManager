import 'dart:typed_data';

import 'package:ota_core/ota_core.dart';
import 'package:test/test.dart';

void main() {
  group('hex fields', () {
    test('encode and decode round trip and reject malformed input', () {
      final bytes = Uint8List.fromList([0x00, 0xff, 0x4f, 0x54, 0x0a]);
      final hex = encodeHexBytes(bytes);
      expect(hex, '00ff4f540a');
      expect(decodeHexBytes(hex), bytes);
      expect(decodeHexBytes('00Ff4F540A'), bytes);
      expect(decodeHexBytes('00f'), isNull);
      expect(decodeHexBytes('zz'), isNull);
    });
  });

  group('ops batch framing', () {
    test('encodes length-prefixed frames as raw bytes', () {
      final frames = [
        Uint8List.fromList([0x4F, 0x54, 0x05, 0x01, 0x02]),
        Uint8List.fromList([0x4F, 0x54, 0x04, 0x01, 0x00, 0x11, 0x22]),
      ];
      expect(
        encodeOpsBatchBytes(frames),
        [
          5,
          0,
          0x4F,
          0x54,
          0x05,
          0x01,
          0x02,
          7,
          0,
          0x4F,
          0x54,
          0x04,
          0x01,
          0x00,
          0x11,
          0x22,
        ],
      );
    });

    test('empty frames encode to an empty batch', () {
      expect(encodeOpsBatchBytes(const []), isEmpty);
    });

    test('fills a window to the firmware batch cap', () {
      Uint8List frame(int length) => Uint8List(length);
      final frames = [for (var i = 0; i < 40; i++) frame(182)];
      // A literal frame carries 2 length bytes + 182, so 11 fit in 2048
      // decoded bytes.
      expect(otaOpsWindow(frames, 0).length, 11);
      expect(otaOpsWindow(frames, 11).length, 11);
    });

    test('stops at the frame cap for small frames', () {
      Uint8List frame(int length) => Uint8List(length);
      final frames = [for (var i = 0; i < 40; i++) frame(7)];
      expect(otaOpsWindow(frames, 0).length, otaOpsMaxFrames);
    });

    test('keeps an over-budget frame alone so the caller progresses', () {
      final frames = [
        Uint8List(otaOpsMaxBatchBytes + 1),
        Uint8List(7),
      ];
      expect(otaOpsWindow(frames, 0).length, 1);
      expect(otaOpsWindow(frames, 2), isEmpty);
      expect(otaOpsWindow(const [], 0), isEmpty);
      expect(otaOpsWindow(frames, -1), isEmpty);
    });
  });

  group('ops reply parsing', () {
    test('parses the next line and status line', () {
      final result = parseOtaOpsReply(
        'next=3\nrunning=v1.2.0 sha=00000000 state=staging size=100 off=10 err=0',
      );
      expect(result.nextExpected, 3);
      expect(result.status, startsWith('running=v1.2.0'));
    });

    test('negative next means no live session', () {
      final result =
          parseOtaOpsReply('next=-1\nrunning=x state=idle size=0 off=0 err=0');
      expect(result.nextExpected, isNull);
      expect(result.status, contains('state=idle'));
    });

    test('tolerates missing lines and whitespace', () {
      expect(parseOtaOpsReply('').nextExpected, isNull);
      expect(parseOtaOpsReply('').status, isEmpty);
      expect(parseOtaOpsReply('next=7').status, isEmpty);
      expect(parseOtaOpsReply('  next=9 \r\n status line ').nextExpected, 9);
      expect(parseOtaOpsReply('next=x\nstate').nextExpected, isNull);
    });
  });
}
