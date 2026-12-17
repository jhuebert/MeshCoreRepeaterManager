import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:ble_ota_core/ble_ota_core.dart';
import 'package:ota_core/ota_core.dart';
import 'package:test/test.dart';

class _FakeTransport implements BleOtaTransport {
  _FakeTransport({this.mtu = 23});

  @override
  final int mtu;
  final StreamController<List<int>> _notifications =
      StreamController.broadcast();
  final List<List<int>> writes = [];
  _FakeFirmware? firmware;
  Object? writeError;
  bool closed = false;

  @override
  Stream<List<int>> get notifications => _notifications.stream;

  void emit(List<int> chunk) {
    if (!_notifications.isClosed) _notifications.add(chunk);
  }

  void failStream(Object error) {
    if (!_notifications.isClosed) _notifications.addError(error);
  }

  Future<void> finishStream() async {
    if (!_notifications.isClosed) await _notifications.close();
  }

  @override
  Future<void> writeRequest(List<int> chunk) async {
    writes.add(List<int>.from(chunk));
    if (writeError != null) throw writeError!;
    firmware?.receive(chunk);
  }

  @override
  Future<void> close() async {
    closed = true;
    if (!_notifications.isClosed) await _notifications.close();
  }
}

/// Minimal in-memory repeater matching BleOtaOpsPolicy.
class _FakeFirmware {
  _FakeFirmware(this.transport);

  final _FakeTransport transport;
  String Function(String command)? onCli;
  String Function(List<int> batch)? onOps;
  List<int> Function(List<int> frame)? onQuery;
  bool emitWrongSeqFirst = false;
  bool emitGarbageFirst = false;
  bool omitResponse = false;

  int? _cmd;
  int? _seq;
  final List<int> _payload = [];
  final List<String> commands = [];
  final List<List<int>> batches = [];
  final List<List<int>> queries = [];

  void receive(List<int> chunk) {
    final parsed = parseBleOtaRequestChunk(chunk);
    if (parsed == null) return;
    if (parsed.flags & bleOtaFlagStart != 0) {
      _cmd = parsed.cmd;
      _seq = parsed.seq;
      _payload.clear();
    }
    if (parsed.cmd != _cmd || parsed.seq != _seq) return;
    _payload.addAll(parsed.payload);
    if (parsed.flags & bleOtaFlagEnd != 0) _handle();
  }

  void _handle() {
    final body = List<int>.from(_payload);
    List<int> bytes;
    if (_cmd == bleOtaCmdCli) {
      final command = utf8.decode(body);
      commands.add(command);
      bytes = utf8.encode(onCli?.call(command) ?? 'OK');
    } else if (_cmd == bleOtaCmdOps) {
      batches.add(body);
      bytes = utf8.encode(onOps?.call(body) ??
          'next=-1\nrunning=v1 sha=0000000000000000 state=idle size=0 off=0 err=0');
    } else if (_cmd == bleOtaCmdQuery) {
      queries.add(body);
      bytes = onQuery?.call(body) ?? utf8.encode('Err - query failed');
    } else {
      bytes = utf8.encode('Err - unknown BLE OTA request');
    }
    if (omitResponse) return;
    final capacity = bleOtaResponseChunkCapacity(transport.mtu);
    if (emitWrongSeqFirst) {
      transport.emit([(_seq! + 1) & 0xFF, 3, ...utf8.encode('stale')]);
    }
    if (emitGarbageFirst) {
      transport.emit([99]);
      transport.emit([_seq!, 0x04, 0x41]);
      transport.emit([_seq!, bleOtaFlagEnd, 0x42]);
    }
    var offset = 0;
    if (bytes.isEmpty) return;
    while (offset < bytes.length) {
      final end =
          offset + capacity > bytes.length ? bytes.length : offset + capacity;
      final flags =
          bleOtaChunkFlags(first: offset == 0, last: end == bytes.length);
      transport.emit([_seq!, flags, ...bytes.sublist(offset, end)]);
      offset = end;
    }
  }
}

void main() {
  group('BLE OTA client', () {
    test('splits long CLI requests and reassembles split responses', () async {
      final transport = _FakeTransport(mtu: 23);
      final firmware = _FakeFirmware(transport);
      transport.firmware = firmware;
      var seen = '';
      firmware.onCli = (command) {
        seen = command;
        return 'OK - a reply longer than the 18-byte response payload';
      };
      final client = BleOtaOpsClient(transport: transport);

      final reply =
          await client.cli('stage 1234 sha256:abc version-with-a-long-name');
      expect(seen, 'stage 1234 sha256:abc version-with-a-long-name');
      expect(reply, 'OK - a reply longer than the 18-byte response payload');
      // 17 payload bytes per request chunk at MTU 23.
      expect(transport.writes.length, greaterThan(1));
      expect(transport.writes.first[2], bleOtaFlagStart);
      expect(transport.writes.last[2], bleOtaFlagEnd);
      expect(transport.writes[1][2], 0);
      await client.close();
      expect(transport.closed, isTrue);
    });

    test('single-chunk requests and responses at MTU 247', () async {
      final transport = _FakeTransport(mtu: 247);
      final firmware = _FakeFirmware(transport);
      transport.firmware = firmware;
      firmware.onCli = (_) => 'OK';
      final client = BleOtaOpsClient(transport: transport);

      expect(await client.status(), 'OK');
      expect(transport.writes, [
        [bleOtaCmdCli, 0, 3, ...utf8.encode('status')],
      ]);
      expect(await client.abort(), 'OK');
      expect(transport.writes.last.sublist(0, 3), [bleOtaCmdCli, 1, 3]);
      expect(transport.writes.last.sublist(3), utf8.encode('abort'));
    });

    test('stage builds the CLI subcommand without the ota prefix', () async {
      final transport = _FakeTransport(mtu: 247);
      final firmware = _FakeFirmware(transport);
      transport.firmware = firmware;
      firmware.onCli = (_) => 'OK - staging armed (size=16) token=deadbeef';
      final client = BleOtaOpsClient(transport: transport);

      final reply =
          await client.stage(size: 16, shaHex: 'abcd', version: 'v1.2.3');
      expect(firmware.commands, ['stage 16 abcd v1.2.3']);
      expect(reply, contains('token=deadbeef'));
    });

    test('postOps sends the raw length-prefixed batch and parses the reply',
        () async {
      final transport = _FakeTransport(mtu: 247);
      final firmware = _FakeFirmware(transport);
      transport.firmware = firmware;
      firmware.onOps = (_) =>
          'next=3\nrunning=v1 sha=0000000000000000 state=staging size=16 off=16 err=0';
      final client = BleOtaOpsClient(transport: transport);
      final frames = [
        Uint8List.fromList([1, 2]),
        Uint8List.fromList([3, 4, 5]),
      ];
      final result = await client.postOps(frames);
      expect(firmware.batches, [
        [2, 0, 1, 2, 3, 0, 3, 4, 5],
      ]);
      expect(result.nextExpected, 3);
      expect(result.status, contains('state=staging'));
      expect(transport.writes, hasLength(1));
      expect(transport.writes.single[0], bleOtaCmdOps);
    });

    test('postOps splits a batch across chunks at MTU 23', () async {
      final transport = _FakeTransport(mtu: 23);
      final firmware = _FakeFirmware(transport);
      transport.firmware = firmware;
      final client = BleOtaOpsClient(transport: transport);
      final frames = [Uint8List.fromList(List<int>.generate(30, (i) => i))];
      final result = await client.postOps(frames);
      expect(result.nextExpected, isNull);
      expect(firmware.batches.single, encodeOpsBatchBytes(frames));
      expect(transport.writes.length, greaterThan(1));
    });

    test('query sends one raw frame and returns raw report bytes', () async {
      final transport = _FakeTransport(mtu: 23);
      final firmware = _FakeFirmware(transport);
      transport.firmware = firmware;
      final report = <int>[
        0x4F,
        0x54,
        0x08,
        ...List<int>.generate(40, (i) => i)
      ];
      firmware.onQuery = (frame) {
        expect(frame, [0x4F, 0x54, 0x07, 0x00, 0x00]);
        return report;
      };
      final client = BleOtaOpsClient(transport: transport);
      final reply = await client
          .query(Uint8List.fromList([0x4F, 0x54, 0x07, 0x00, 0x00]));
      expect(reply, report);
      expect(firmware.queries.single, [0x4F, 0x54, 0x07, 0x00, 0x00]);
      expect(transport.writes.first[0], bleOtaCmdQuery);
      expect(transport.writes.length, 1);
    });

    test('query turns an ASCII error reply into a friendly failure', () async {
      final transport = _FakeTransport(mtu: 247);
      final firmware = _FakeFirmware(transport);
      transport.firmware = firmware;
      firmware.onQuery = (_) => utf8.encode('Err - query failed');
      final client = BleOtaOpsClient(transport: transport);
      await expectLater(
        client.query(Uint8List.fromList([0x4F, 0x54, 0x07, 0, 0])),
        throwsA(isA<BleOtaOpsException>()
            .having((e) => e.friendly, 'friendly', contains('query failed'))),
      );
      await expectLater(
        client.query(Uint8List.fromList([1, 2, 3, 4])),
        throwsA(isA<BleOtaOpsException>()),
      );
      await expectLater(
        client.query(Uint8List(bleOtaMaxQueryFrame + 1)),
        throwsA(isA<BleOtaOpsException>()),
      );
    });

    test('postOps treats an Err reply as a refused window', () async {
      final transport = _FakeTransport(mtu: 247);
      final firmware = _FakeFirmware(transport);
      transport.firmware = firmware;
      firmware.onOps = (_) => 'Err - bad ops framing';
      final client = BleOtaOpsClient(transport: transport);
      await expectLater(
        client.postOps([
          Uint8List.fromList([1])
        ]),
        throwsA(isA<BleOtaOpsException>()
            .having((e) => e.friendly, 'friendly', contains('bad ops'))),
      );
    });

    test('rejects malformed and oversized CLI requests before writing',
        () async {
      final transport = _FakeTransport(mtu: 247);
      final client = BleOtaOpsClient(transport: transport);
      await expectLater(client.cli('x' * (bleOtaMaxCliBody + 1)),
          throwsA(isA<BleOtaOpsException>()));
      await expectLater(
          client.cli('st\u0000atus'), throwsA(isA<BleOtaOpsException>()));
      expect(transport.writes, isEmpty);
    });

    test('rejects empty, oversized and too many ops before writing', () async {
      final transport = _FakeTransport(mtu: 247);
      final client = BleOtaOpsClient(transport: transport);
      await expectLater(
          client.postOps(const []), throwsA(isA<BleOtaOpsException>()));
      await expectLater(
        client.postOps(List.generate(17, (_) => Uint8List(1))),
        throwsA(isA<BleOtaOpsException>()),
      );
      await expectLater(
        client.postOps([Uint8List(bleOtaMaxRequestBody + 1)]),
        throwsA(isA<BleOtaOpsException>()),
      );
      expect(transport.writes, isEmpty);
    });

    test('ignores stale, malformed and mismatched response chunks', () async {
      final transport = _FakeTransport(mtu: 23);
      final firmware = _FakeFirmware(transport)
        ..emitWrongSeqFirst = true
        ..emitGarbageFirst = true;
      transport.firmware = firmware;
      firmware.onCli = (_) => 'OK - good reply that spans multiple chunks';
      final client = BleOtaOpsClient(transport: transport);
      expect(
          await client.status(), 'OK - good reply that spans multiple chunks');
    });

    test('a lost reply times out as a friendly error', () async {
      final transport = _FakeTransport(mtu: 247);
      final firmware = _FakeFirmware(transport)..omitResponse = true;
      transport.firmware = firmware;
      final client = BleOtaOpsClient(
        transport: transport,
        timeout: const Duration(milliseconds: 20),
      );
      await expectLater(
        client.status(),
        throwsA(isA<BleOtaOpsException>()
            .having((e) => e.friendly, 'friendly', contains('timed out'))),
      );
    });

    test('an ops batch uses opsTimeout for slow repeater flash writes',
        () async {
      final transport = _FakeTransport(mtu: 247);
      final firmware = _FakeFirmware(transport)..omitResponse = true;
      transport.firmware = firmware;
      final client = BleOtaOpsClient(
        transport: transport,
        timeout: const Duration(seconds: 1),
        opsTimeout: const Duration(milliseconds: 20),
      );
      await expectLater(
        client.postOps([
          Uint8List.fromList([0x4F, 0x54, 0x00, 0x00, 0x00])
        ]),
        throwsA(isA<BleOtaOpsException>()
            .having((e) => e.friendly, 'friendly', contains('timed out'))),
      );
    });

    test('write failures, stream errors and close become friendly errors',
        () async {
      final transport = _FakeTransport(mtu: 247);
      transport.writeError = StateError('link gone');
      final client = BleOtaOpsClient(transport: transport);
      await expectLater(
        client.status(),
        throwsA(isA<BleOtaOpsException>()
            .having((e) => e.friendly, 'friendly', contains('link gone'))),
      );

      final streamFail = _FakeTransport(mtu: 247);
      streamFail.firmware = _FakeFirmware(streamFail)..omitResponse = true;
      final failing = BleOtaOpsClient(
        transport: streamFail,
        timeout: const Duration(seconds: 1),
      );
      final pending = failing.status();
      await Future<void>.delayed(Duration.zero);
      streamFail.failStream(StateError('radio gone'));
      await expectLater(
        pending,
        throwsA(isA<BleOtaOpsException>()
            .having((e) => e.friendly, 'friendly', contains('radio gone'))),
      );

      final closed = _FakeTransport(mtu: 247);
      closed.firmware = _FakeFirmware(closed)..omitResponse = true;
      final closing = BleOtaOpsClient(
        transport: closed,
        timeout: const Duration(seconds: 1),
      );
      final pendingClose = closing.status();
      await Future<void>.delayed(Duration.zero);
      await closed.finishStream();
      await expectLater(
        pendingClose,
        throwsA(isA<BleOtaOpsException>()
            .having((e) => e.friendly, 'friendly', contains('closed'))),
      );
      await closing.close();
      await closing.close();
      expect(closed.closed, isTrue);
      await expectLater(closing.status(), throwsA(isA<BleOtaOpsException>()));
    });

    test('rejects a response larger than the firmware response cap', () async {
      final transport = _FakeTransport(mtu: 247);
      final firmware = _FakeFirmware(transport);
      transport.firmware = firmware;
      firmware.onCli = (_) => 'x' * (bleOtaMaxResponseBody + 1);
      final client = BleOtaOpsClient(transport: transport);
      await expectLater(
        client.status(),
        throwsA(isA<BleOtaOpsException>()
            .having((e) => e.friendly, 'friendly', contains('too long'))),
      );
    });

    test('rejects a link whose ATT MTU cannot carry a header', () async {
      final transport = _FakeTransport(mtu: 6);
      final client = BleOtaOpsClient(transport: transport);
      await expectLater(client.status(), throwsA(isA<BleOtaOpsException>()));
      expect(transport.writes, isEmpty);
    });

    test('serializes concurrent requests and increments the sequence byte',
        () async {
      final transport = _FakeTransport(mtu: 247);
      final firmware = _FakeFirmware(transport);
      transport.firmware = firmware;
      firmware.onCli = (command) => 'reply:$command';
      final client = BleOtaOpsClient(transport: transport);

      final first = client.cli('one');
      final second = client.postOps([
        Uint8List.fromList([1, 2])
      ]);
      expect(await first, 'reply:one');
      expect((await second).nextExpected, isNull);
      expect(transport.writes[0][1], 0);
      expect(transport.writes[1][1], 1);
    });
  });
}
