import 'package:ble_ota_core/ble_ota_core.dart';
import 'package:test/test.dart';

void main() {
  group('BLE OTA policy', () {
    test('chunk capacities account for ATT and OTA headers', () {
      expect(bleOtaRequestChunkCapacity(23), 17);
      expect(bleOtaRequestChunkCapacity(247), 241);
      expect(bleOtaRequestChunkCapacity(6), 0);
      expect(bleOtaRequestChunkCapacity(5), 0);
      expect(bleOtaResponseChunkCapacity(23), 18);
      expect(bleOtaResponseChunkCapacity(247), 242);
      expect(bleOtaResponseChunkCapacity(5), 0);
      expect(bleOtaResponseChunkCapacity(4), 0);
    });

    test('command and flag validation matches the firmware mask', () {
      expect(bleOtaValidCmd(bleOtaCmdCli), isTrue);
      expect(bleOtaValidCmd(bleOtaCmdOps), isTrue);
      expect(bleOtaValidCmd(bleOtaCmdQuery), isTrue);
      expect(bleOtaValidCmd(0), isFalse);
      expect(bleOtaValidCmd(4), isFalse);
      expect(bleOtaValidFlags(0), isTrue);
      expect(bleOtaValidFlags(bleOtaFlagMask), isTrue);
      expect(bleOtaValidFlags(0x04), isFalse);
      expect(bleOtaChunkFlags(first: true, last: false), bleOtaFlagStart);
      expect(bleOtaChunkFlags(first: false, last: true), bleOtaFlagEnd);
      expect(bleOtaChunkFlags(first: true, last: true), 3);
      expect(bleOtaChunkFlags(first: false, last: false), 0);
    });

    test('request chunk round trip and validation', () {
      final payload = [0x4F, 0x54, 0x05, 0x00, 0x00];
      final chunk = buildBleOtaRequestChunk(
          cmd: bleOtaCmdOps, seq: 9, flags: bleOtaFlagStart, payload: payload);
      expect(chunk, [bleOtaCmdOps, 9, 1, ...payload]);
      final parsed = parseBleOtaRequestChunk(chunk)!;
      expect(parsed.cmd, bleOtaCmdOps);
      expect(parsed.seq, 9);
      expect(parsed.flags, 1);
      expect(parsed.payload, payload);

      expect(parseBleOtaRequestChunk([1, 2]), isNull);
      expect(parseBleOtaRequestChunk([99, 0, 3]), isNull);
      expect(parseBleOtaRequestChunk([bleOtaCmdOps, 0, 0x04]), isNull);
      expect(
          parseBleOtaRequestChunk([bleOtaCmdOps, 0, bleOtaFlagStart])!.payload,
          isEmpty);
      expect(
          () => buildBleOtaRequestChunk(
              cmd: 99, seq: 0, flags: 0, payload: const []),
          throwsArgumentError);
      expect(
          () => buildBleOtaRequestChunk(
              cmd: bleOtaCmdCli, seq: 0, flags: 0x04, payload: const []),
          throwsArgumentError);
    });

    test('splits a request to the ATT MTU with start and end flags', () {
      final payload = List<int>.generate(40, (i) => i);
      final chunks = buildBleOtaRequestChunks(
        cmd: bleOtaCmdCli,
        seq: 3,
        payload: payload,
        attMtu: 23,
      );
      expect(chunks, hasLength(3));
      expect(chunks[0].length, 3 + 17);
      expect(chunks[0][2], bleOtaFlagStart);
      expect(chunks[1].length, 3 + 17);
      expect(chunks[1][2], 0);
      expect(chunks[2].length, 3 + 6);
      expect(chunks[2][2], bleOtaFlagEnd);
      final rebuilt = <int>[];
      for (final chunk in chunks) {
        rebuilt.addAll(parseBleOtaRequestChunk(chunk)!.payload);
      }
      expect(rebuilt, payload);
    });

    test('empty request body still produces one chunk', () {
      final chunks = buildBleOtaRequestChunks(
        cmd: bleOtaCmdCli,
        seq: 1,
        payload: const [],
        attMtu: 23,
      );
      expect(chunks, [
        [bleOtaCmdCli, 1, 3],
      ]);
      expect(
          () => buildBleOtaRequestChunks(
              cmd: bleOtaCmdCli, seq: 0, payload: const [], attMtu: 6),
          throwsArgumentError);
    });

    test('response chunk parse rejects bad flags and short frames', () {
      final parsed = parseBleOtaResponseChunk([4, 3, 0x41, 0x42])!;
      expect(parsed.seq, 4);
      expect(parsed.flags, 3);
      expect(parsed.payload, [0x41, 0x42]);
      expect(parseBleOtaResponseChunk([4]), isNull);
      expect(parseBleOtaResponseChunk([4, 0x04]), isNull);
    });

    test('advertised limits mirror the firmware and wire contract', () {
      expect(bleOtaMaxRequestBody, 2048);
      expect(bleOtaMaxResponseBody, 192);
      expect(bleOtaMaxCliBody, 184);
      expect(bleOtaMaxQueryFrame, 192);
      expect(bleOtaIdleTimeout.inSeconds, 120);
      expect(BleOtaUuids.service, '4f544f00-424c-454f-5441-000000000001');
      expect(BleOtaUuids.request, '4f544f00-424c-454f-5441-000000000002');
      expect(BleOtaUuids.response, '4f544f00-424c-454f-5441-000000000003');
    });
  });
}
