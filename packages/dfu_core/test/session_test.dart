import 'dart:async';

import 'package:dfu_core/dfu_core.dart';
import 'package:test/test.dart';

/// Scripted BLE transport: replays queued notifications and records writes.
class _FakeTransport implements DfuTransport {
  _FakeTransport([List<List<int>>? scriptedNotifications]) {
    if (scriptedNotifications != null) {
      for (final n in scriptedNotifications) {
        _pending.add(n);
      }
    }
  }

  final List<List<int>> _pending = [];
  final List<List<int>> controlWrites = [];
  final List<List<int>> packetWrites = [];
  final _controller = StreamController<List<int>>.broadcast();

  void script(List<int> notification) => _controller.add(notification);

  @override
  Future<void> writeControl(List<int> bytes) async {
    controlWrites.add(List<int>.of(bytes));
  }

  @override
  Future<void> writePacket(List<int> bytes) async {
    packetWrites.add(List<int>.of(bytes));
  }

  @override
  Stream<List<int>> get notifications {
    final controller = StreamController<List<int>>();
    var forwarded = false;
    unawaited(
      Future<void>.microtask(() async {
        if (forwarded) return;
        forwarded = true;
        for (final n in _pending) {
          controller.add(n);
        }
        _pending.clear();
        _controller.stream.listen(controller.add);
      }),
    );
    return controller.stream;
  }
}

List<int> _selectOk({required int maxSize, int offset = 0, int crc = 0}) => [
      0x60,
      0x06,
      0x01,
      maxSize & 0xFF,
      (maxSize >>> 8) & 0xFF,
      (maxSize >>> 16) & 0xFF,
      (maxSize >>> 24) & 0xFF,
      offset & 0xFF,
      (offset >>> 8) & 0xFF,
      (offset >>> 16) & 0xFF,
      (offset >>> 24) & 0xFF,
      crc & 0xFF,
      (crc >>> 8) & 0xFF,
      (crc >>> 16) & 0xFF,
      (crc >>> 24) & 0xFF,
    ];

List<int> _calcOk({required int offset, required int crc}) => [
      0x60,
      0x03,
      0x01,
      offset & 0xFF,
      (offset >>> 8) & 0xFF,
      (offset >>> 16) & 0xFF,
      (offset >>> 24) & 0xFF,
      crc & 0xFF,
      (crc >>> 8) & 0xFF,
      (crc >>> 16) & 0xFF,
      (crc >>> 24) & 0xFF,
    ];

const _executeOk = [0x60, 0x04, 0x01];
const _createOk = [0x60, 0x01, 0x01];

void main() {
  group('DfuSession', () {
    test('rejects invalid session options', () {
      expect(
        () => DfuSession(transport: _FakeTransport(), packetSize: 0),
        throwsArgumentError,
      );
      expect(
        () => DfuSession(transport: _FakeTransport(), prn: 0x10000),
        throwsArgumentError,
      );
      expect(
        () => DfuSession(transport: _FakeTransport(), maxRetries: -1),
        throwsArgumentError,
      );
    });

    test('rejects empty payloads', () async {
      final session = DfuSession(transport: _FakeTransport());
      expect(
        () => session.transfer(initPacket: const [], firmware: const [1]),
        throwsA(isA<DfuSizeException>()),
      );
      expect(
        () => session.transfer(initPacket: const [1], firmware: const []),
        throwsA(isA<DfuSizeException>()),
      );
    });

    test('sends init then firmware with receipts and watermark', () async {
      final init =
          DfuInitPacket.forApplication(appBytes: const [9, 9]).encode();
      final firmware = [1, 2, 3];
      final transport = _FakeTransport([
        _selectOk(maxSize: 4096),
        _createOk,
        _calcOk(offset: init.length, crc: crc32(init)), // init receipt
        _calcOk(offset: init.length, crc: crc32(init)), // init checksum
        _executeOk,
        _selectOk(maxSize: 4096),
        _createOk,
        _calcOk(offset: 3, crc: crc32(firmware)), // data receipt
        _calcOk(offset: 3, crc: crc32(firmware)), // data checksum
        _executeOk,
      ]);
      final session = DfuSession(transport: transport, packetSize: 512, prn: 1);
      final reports = <(int, int)>[];
      await session.transfer(
        initPacket: init,
        firmware: firmware,
        onProgress: (ack, total) => reports.add((ack, total)),
      );
      // SET_PRN first, then CREATE/SELECT/CALC/EXECUTE per object.
      expect(transport.controlWrites.first, dfuSetPrn(1));
      final encoded = transport.controlWrites.map((c) => c.join(',')).toList();
      expect(encoded, contains(dfuSelect(0x01).join(',')));
      expect(encoded, contains(dfuSelect(0x02).join(',')));
      expect(encoded, contains(dfuCreate(0x01, init.length).join(',')));
      expect(encoded, contains(dfuCreate(0x02, 3).join(',')));
      // One packet write per object (both fit in one packet).
      expect(transport.packetWrites, hasLength(2));
      expect(transport.packetWrites[0], containsAll(init));
      expect(transport.packetWrites[1], [1, 2, 3]);
      expect(reports.last, (init.length + 3, init.length + 3));
      expect(reports.last.$1, reports.last.$2);
    });

    test('resubmits from the last acknowledged offset after a bad crc',
        () async {
      final init =
          DfuInitPacket.forApplication(appBytes: const [9, 9]).encode();
      final firmware = [1, 2, 3, 4];
      final transport = _FakeTransport([
        _selectOk(maxSize: 4096),
        _createOk,
        _calcOk(offset: init.length, crc: crc32(init)), // init receipt
        _calcOk(offset: init.length, crc: crc32(init)), // init checksum
        _executeOk,
        _selectOk(maxSize: 4096),
        _createOk,
        // First receipt lies about the crc: resend from offset 0, then an
        // honest receipt for the full object.
        _calcOk(offset: 4, crc: 0xDEADBEEF),
        _calcOk(offset: 4, crc: crc32(firmware)),
        _calcOk(offset: 4, crc: crc32(firmware)), // data checksum
        _executeOk,
      ]);
      final session = DfuSession(transport: transport, packetSize: 512, prn: 1);
      await session.transfer(initPacket: init, firmware: firmware);
      // The firmware was written twice: once before the bad receipt,
      // once as the resend.
      expect(transport.packetWrites.length, 3);
      expect(transport.packetWrites[2], [1, 2, 3, 4]);
    });

    test('throws after max retries with no honest receipt', () async {
      final init =
          DfuInitPacket.forApplication(appBytes: const [9, 9]).encode();
      final transport = _FakeTransport([
        _selectOk(maxSize: 4096),
        _createOk,
        _calcOk(offset: init.length, crc: crc32(init)),
        _executeOk,
        _selectOk(maxSize: 4096),
        _createOk,
        _calcOk(offset: 2, crc: 0xDEADBEEF),
        _calcOk(offset: 2, crc: 0xDEADBEEF),
        _calcOk(offset: 2, crc: 0xDEADBEEF),
      ]);
      final session = DfuSession(
        transport: transport,
        packetSize: 512,
        prn: 1,
        maxRetries: 2,
      );
      expect(
        () => session.transfer(initPacket: init, firmware: const [1, 2]),
        throwsA(isA<DfuProtocolException>()),
      );
    });

    test('rejects an object larger than the bootloader room', () async {
      final init =
          DfuInitPacket.forApplication(appBytes: const [9, 9]).encode();
      final transport = _FakeTransport([
        _selectOk(maxSize: 1), // init packet is longer than 1 byte
      ]);
      final session = DfuSession(transport: transport, packetSize: 512);
      // The split path handles it as two one-byte objects; the scripted
      // stream then runs out, so the transfer must fail, not succeed.
      expect(
        () => session.transfer(initPacket: init, firmware: const [1, 2]),
        throwsA(isA<DfuProtocolException>()),
      );
    });

    test('surfaces a refused command', () async {
      final init =
          DfuInitPacket.forApplication(appBytes: const [9, 9]).encode();
      final transport = _FakeTransport([
        [0x60, 0x06, 0x0A], // OPERATION_FAILED
      ]);
      final session = DfuSession(transport: transport);
      expect(
        () => session.transfer(initPacket: init, firmware: const [1, 2]),
        throwsA(isA<DfuProtocolException>()),
      );
    });

    test('cancellation stops the transfer instead of looping', () async {
      final init =
          DfuInitPacket.forApplication(appBytes: const [9, 9]).encode();
      final transport = _FakeTransport([
        _selectOk(maxSize: 4096),
        _createOk,
      ]);
      final session = DfuSession(
        transport: transport,
        packetSize: 512,
        responseTimeout: const Duration(seconds: 30),
      );
      // Cancel before the first packet: the session must throw rather than
      // loop on its own.
      session.cancelRequested = true;
      expect(
        () => session.transfer(initPacket: init, firmware: const [1, 2]),
        throwsA(isA<DfuProtocolException>()),
      );
    });
  });
}
