import 'package:dfu_core/dfu_core.dart';
import 'package:test/test.dart';

void main() {
  group('DfuInitPacket', () {
    test('encodes the seed packet byte for byte', () {
      final app = List<int>.generate(4, (i) => i); // 00 01 02 03
      final packet = DfuInitPacket.forApplication(
        appBytes: app,
        deviceType: 0x0052,
        deviceRevision: 0xFFFF,
        applicationVersion: 0xFFFFFFFF,
        softDeviceRequests: [0x00B6],
      );
      // device_type, device_rev, app_version, sd_len, sd_req, crc16.
      expect(packet.encode(), [
        0x52, 0x00, // 0x0052
        0xFF, 0xFF, // 0xFFFF
        0xFF, 0xFF, 0xFF, 0xFF, // 0xFFFFFFFF
        0x01, 0x00, // one SoftDevice id
        0xB6, 0x00, // 0x00B6 (S140 v6)
        0xF1, 0xE5, // crc16 of 00 01 02 03: 0xE5F1
      ]);
    });

    test('covers S140 v6 and v7 in one packet', () {
      final packet = DfuInitPacket.forApplication(
        appBytes: const [1, 2, 3],
        softDeviceRequests: [sdReqS140v6, sdReqS140v7],
      );
      final bytes = packet.encode();
      expect(bytes.sublist(8, 10), [0x02, 0x00]);
      expect(bytes.sublist(10, 14), [0xB6, 0x00, 0x23, 0x01]);
      expect(bytes, hasLength(10 + 4 + 2));
    });

    test('crc16 covers the image bytes', () {
      final packet = DfuInitPacket.forApplication(appBytes: 'hello'.codeUnits);
      expect(packet.firmwareCrc16, crc16CcittFalse('hello'.codeUnits));
      final empty = DfuInitPacket.forApplication(appBytes: const [0]);
      expect(empty.firmwareCrc16, crc16CcittFalse(const [0]));
    });

    test('rejects an empty image', () {
      expect(
        () => DfuInitPacket.forApplication(appBytes: const []),
        throwsArgumentError,
      );
    });

    test('rejects an empty SoftDevice list', () {
      expect(
        () => DfuInitPacket.forApplication(
          appBytes: const [1],
          softDeviceRequests: const [],
        ),
        throwsArgumentError,
      );
    });

    test('rejects out-of-range fields', () {
      expect(
        () => DfuInitPacket.forApplication(
            appBytes: const [1], deviceType: 0x10000),
        throwsArgumentError,
      );
      expect(
        () => DfuInitPacket.forApplication(
            appBytes: const [1], deviceRevision: -1),
        throwsArgumentError,
      );
      expect(
        () => DfuInitPacket.forApplication(
            appBytes: const [1], applicationVersion: 0x100000000),
        throwsArgumentError,
      );
      expect(
        () => DfuInitPacket.forApplication(
            appBytes: const [1], softDeviceRequests: const [0x10000]),
        throwsArgumentError,
      );
    });
  });
}
