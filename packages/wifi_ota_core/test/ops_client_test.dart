import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:wifi_ota_core/wifi_ota_core.dart';
import 'package:test/test.dart';

class FakeOpsClient extends http.BaseClient {
  FakeOpsClient(this.responses, {this.throwOnSend = false});

  final Map<String, (int, String)> responses;
  final bool throwOnSend;
  String? lastPath;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    lastPath = request.url.path;
    if (throwOnSend) throw http.ClientException('no route');
    final entry = responses['${request.method} ${request.url.path}'];
    if (entry == null) {
      return http.StreamedResponse(Stream.value(utf8.encode('OK')), 404);
    }
    return http.StreamedResponse(Stream.value(utf8.encode(entry.$2)), entry.$1);
  }
}

class HangClient extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      Completer<http.StreamedResponse>().future;
}

void main() {
  const base = 'http://192.168.4.1:8080';

  group('wifi ops base', () {
    test('maps the update page to the ops port', () {
      final ops = wifiOpsBase(Uri.parse('http://192.168.4.1/update'));
      expect(ops.host, '192.168.4.1');
      expect(ops.port, 8080);
    });
  });

  group('ops batch codec', () {
    test('encodes length-prefixed frames as hex', () {
      final frames = [
        Uint8List.fromList([0x4F, 0x54, 0x05, 0x01, 0x02]),
        Uint8List.fromList([0x4F, 0x54, 0x04, 0x01, 0x00, 0x11, 0x22]),
      ];
      expect(
          encodeOpsBatch(frames),
          '05004f54050102'
          '07004f540401001122');
    });

    test('parses the next line and status line', () {
      final result = parseOpsReply(
        'next=3\nrunning=v1.2.0 sha=00000000 state=staging size=100 off=10 err=0',
      );
      expect(result.nextExpected, 3);
      expect(result.status, startsWith('running=v1.2.0'));
      final empty =
          parseOpsReply('next=-1\nrunning=x state=idle size=0 off=0 err=0');
      expect(empty.nextExpected, isNull);
    });

    test('parses the stage token line', () {
      expect(
        parseStageToken('OK - staging armed (size=123) token=deadbeef'),
        0xdeadbeef,
      );
      expect(parseStageToken('Err - refused'), isNull);
    });
  });

  group('ops window', () {
    Uint8List frame(int length) => Uint8List(length);

    test('fills a window to the firmware batch cap', () {
      final frames = [for (var i = 0; i < 40; i++) frame(182)];
      // A literal frame carries 2 length bytes + 182, so 11 fit in 2048
      // decoded bytes and 4096 hex chars.
      expect(opsWindow(frames, 0).length, 11);
      expect(opsWindow(frames, 11).length, 11);
    });

    test('stops at the frame cap for small frames', () {
      final frames = [for (var i = 0; i < 40; i++) frame(7)];
      expect(opsWindow(frames, 0).length, wifiOpsMaxFrames);
    });

    test('keeps an over-budget frame alone so the caller progresses', () {
      final frames = [frame(wifiOpsMaxBatchBytes + 1), frame(7)];
      expect(opsWindow(frames, 0).length, 1);
      expect(opsWindow(frames, 2), isEmpty);
    });
  });

  group('ops client', () {
    test('stage, ops, status, apply and abort happy path', () async {
      final client = WifiOtaOpsClient(
        client: FakeOpsClient({
          'POST /ota/stage': (
            200,
            'OK - staging armed (size=16) token=deadbeef'
          ),
          'POST /ota/ops': (
            200,
            'next=3\nrunning=v1 state=staging size=16 off=16 err=0'
          ),
          'GET /ota/status': (
            200,
            'running=v1 state=ready size=16 off=16 err=0'
          ),
          'POST /ota/apply': (200, 'OK - applied; rebooting'),
          'POST /ota/abort': (200, 'OK - aborted'),
        }),
      );
      final uri = Uri.parse(base);
      final stage =
          await client.stage(uri, size: 16, shaHex: 'ab', version: 'v1');
      expect(parseStageToken(stage), 0xdeadbeef);
      final ops = await client.postOps(uri, [
        Uint8List.fromList([1, 2])
      ]);
      expect(ops.nextExpected, 3);
      expect(await client.status(uri), contains('ready'));
      expect(await client.apply(uri), contains('applied'));
      expect(await client.abort(uri), contains('aborted'));
      client.close();
    });

    test('query posts a hex frame and decodes the hex report', () async {
      final fake = FakeOpsClient({
        'POST /ota/query': (200, '4f5408001122'),
      });
      final client = WifiOtaOpsClient(client: fake);
      final report = await client.query(
          Uri.parse(base), Uint8List.fromList([0x4F, 0x54, 0x07, 0, 0]));
      expect(fake.lastPath, '/ota/query');
      expect(report, [0x4F, 0x54, 0x08, 0x00, 0x11, 0x22]);
      client.close();
    });

    test('query 404 becomes notFound and malformed hex is refused', () async {
      final missing = WifiOtaOpsClient(client: FakeOpsClient({}));
      try {
        await missing.query(
            Uri.parse(base), Uint8List.fromList([0x4F, 0x54, 0x07, 0, 0]));
        fail('expected throw');
      } on WifiOtaOpsException catch (e) {
        expect(e.notFound, isTrue);
      }
      missing.close();
      final bad = WifiOtaOpsClient(
          client: FakeOpsClient({'POST /ota/query': (200, '4f54')}));
      await expectLater(
        bad.query(
            Uri.parse(base), Uint8List.fromList([0x4F, 0x54, 0x07, 0, 0])),
        throwsA(isA<WifiOtaOpsException>()),
      );
      bad.close();
    });

    test('a stalled request times out as a friendly error', () async {
      final client = WifiOtaOpsClient(
        client: HangClient(),
        timeout: const Duration(milliseconds: 10),
      );
      final uri = Uri.parse(base);
      Future<void> expectTimedOut(Future<Object?> Function() run) async {
        try {
          await run();
          fail('expected throw');
        } on WifiOtaOpsException catch (e) {
          expect(e.friendly, contains('timed out'));
        }
      }

      await expectTimedOut(
          () => client.stage(uri, size: 1, shaHex: 'a', version: 'v'));
      await expectTimedOut(() => client.postOps(uri, [
            Uint8List.fromList([1])
          ]));
      await expectTimedOut(() => client.status(uri));
      await expectTimedOut(() => client.apply(uri));
      await expectTimedOut(() => client.abort(uri));
      client.close();
    });

    test('404 becomes notFound', () async {
      final client = WifiOtaOpsClient(client: FakeOpsClient({}));
      try {
        await client.status(Uri.parse(base));
        fail('expected throw');
      } on WifiOtaOpsException catch (e) {
        expect(e.notFound, isTrue);
      }
      client.close();
    });

    test('transport and refusal errors become friendly', () async {
      final failing = WifiOtaOpsClient(
        client: FakeOpsClient({}, throwOnSend: true),
      );
      expect(
        () => failing.status(Uri.parse(base)),
        throwsA(isA<WifiOtaOpsException>()),
      );
      expect(
        () =>
            failing.stage(Uri.parse(base), size: 1, shaHex: 'a', version: 'v'),
        throwsA(isA<WifiOtaOpsException>()),
      );
      expect(
        () => failing.postOps(Uri.parse(base), [
          Uint8List.fromList([1])
        ]),
        throwsA(isA<WifiOtaOpsException>()),
      );
      expect(
        () => failing.apply(Uri.parse(base)),
        throwsA(isA<WifiOtaOpsException>()),
      );
      expect(
        () => failing.abort(Uri.parse(base)),
        throwsA(isA<WifiOtaOpsException>()),
      );
      final refused = WifiOtaOpsClient(
        client: FakeOpsClient({
          'POST /ota/stage': (500, 'Err - refused'),
          'POST /ota/ops': (500, 'Err - bad ops'),
          'POST /ota/apply': (500, 'Err - no verified staging'),
          'POST /ota/abort': (500, 'Err - refused'),
          'GET /ota/status': (500, 'Err - refused'),
        }),
      );
      expect(
        () =>
            refused.stage(Uri.parse(base), size: 1, shaHex: 'a', version: 'v'),
        throwsA(isA<WifiOtaOpsException>()),
      );
      expect(
        () => refused.postOps(Uri.parse(base), [
          Uint8List.fromList([1])
        ]),
        throwsA(isA<WifiOtaOpsException>()),
      );
      expect(
        () => refused.status(Uri.parse(base)),
        throwsA(isA<WifiOtaOpsException>()),
      );
      expect(
        () => refused.apply(Uri.parse(base)),
        throwsA(isA<WifiOtaOpsException>()),
      );
      expect(
        () => refused.abort(Uri.parse(base)),
        throwsA(isA<WifiOtaOpsException>()),
      );
      failing.close();
      refused.close();
    });

    test('compact node errors are translated for the operator', () async {
      final client = WifiOtaOpsClient(
        client: FakeOpsClient({
          'POST /ota/stage': (400, 'Err - battery'),
          'POST /ota/apply': (400, 'Err - state'),
        }),
      );
      try {
        await client.stage(Uri.parse(base), size: 1, shaHex: 'a', version: 'v');
        fail('expected throw');
      } on WifiOtaOpsException catch (e) {
        expect(e.friendly, contains('battery gate active'));
      }
      try {
        await client.apply(Uri.parse(base));
        fail('expected throw');
      } on WifiOtaOpsException catch (e) {
        expect(e.friendly, contains('no verified staging'));
      }
      client.close();
    });

    test('404 on every endpoint becomes notFound', () async {
      final client = WifiOtaOpsClient(client: FakeOpsClient({}));
      final uri = Uri.parse(base);
      Future<bool> isNotFound(Future<void> Function() run) async {
        try {
          await run();
          return false;
        } on WifiOtaOpsException catch (e) {
          return e.notFound;
        }
      }

      expect(
          await isNotFound(() async =>
              client.stage(uri, size: 1, shaHex: 'a', version: 'v')),
          isTrue);
      expect(
          await isNotFound(() async => client.postOps(uri, [
                Uint8List.fromList([1])
              ])),
          isTrue);
      expect(await isNotFound(() async => client.apply(uri)), isTrue);
      expect(await isNotFound(() async => client.abort(uri)), isTrue);
      expect(await isNotFound(() async => client.status(uri)), isTrue);
      client.close();
    });
  });
}
