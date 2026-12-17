import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:companion_client/companion_client.dart';
import 'package:device_link/device_link.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:mesh_protocol/mesh_protocol.dart';
import 'package:meshcore_repeater_manager/app_state.dart';
import 'package:meshcore_repeater_manager/services/board_family.dart';
import 'package:meshcore_repeater_manager/services/resume_controller.dart';
import 'package:meshcore_repeater_manager/services/resume_store.dart';
import 'package:meshcore_repeater_manager/services/update_flow.dart';
import 'package:meshcore_repeater_manager/services/wifi_connector.dart';
import 'package:meshcore_repeater_manager/services/wifi_status.dart';
import 'package:ota_core/ota_core.dart';
import 'package:wifi_ota_core/wifi_ota_core.dart';

import 'support.dart';

class _ScriptedClient extends CompanionClient {
  _ScriptedClient(super.link, this.replies);

  final Map<String, String> replies;
  final List<String> commands = [];
  int statusCalls = 0;
  void Function(String command)? onCommand;
  int throwOnStatusCall = -1;

  @override
  Future<LoginResult> login(Contact target, String password,
      {Duration timeout = const Duration(seconds: 45)}) async {
    commands.add('login');
    return const LoginResult(ok: true, isAdmin: true);
  }

  @override
  Future<String> remoteCli(Contact target, String command,
      {Duration timeout = const Duration(seconds: 45)}) async {
    commands.add(command);
    onCommand?.call(command);
    if (command == 'ota status') {
      statusCalls++;
      if (statusCalls == throwOnStatusCall) {
        throw CompanionTimeoutException('timed out');
      }
      final ready = replies['ota status:ready'] ?? 'false';
      if (statusCalls > 1 && ready == 'true') {
        return replies['ota status:readyLine']!;
      }
    }
    for (final entry in replies.entries) {
      if (entry.key.startsWith('ota status:')) continue;
      if (command.startsWith(entry.key)) {
        if (entry.value == '__timeout__') {
          throw CompanionTimeoutException('timed out');
        }
        return entry.value;
      }
    }
    return 'OK';
  }
}

class _FakeHttp extends http.BaseClient {
  _FakeHttp(this.identity, {this.failFirstGet = false});

  final String identity;
  final bool failFirstGet;
  int _gets = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.method == 'GET') {
      _gets++;
      if (failFirstGet && _gets == 1) {
        return http.StreamedResponse(Stream.value(utf8.encode('offline')), 500);
      }
    }
    final text = request.method == 'GET' ? identity : 'OK';
    return http.StreamedResponse(Stream.value(utf8.encode(text)), 200);
  }
}

Future<AppState> _appWithFlow(Map<String, String> replies) async {
  final app = AppState();
  app.tcpLinkFactory = (_, __) {
    final link = FakeDeviceLink();
    link.frameHandler = (frame) {
      if (frame.isEmpty) return;
      if (frame[0] == cmdGetContacts) {
        link.simulatePush(
            Uint8List.fromList([respCodeEndOfContacts, 0, 0, 0, 0]));
      } else if (frame[0] == cmdSyncNextMessage) {
        link.simulatePush(Uint8List.fromList([respCodeNoMoreMessages]));
      }
    };
    return link;
  };
  app.clientFactory = (link) => _ScriptedClient(link, replies);
  await app.connectTcp(host: '127.0.0.1', port: 5000);
  app.selectTarget(contact('Roof'));
  return app;
}

Future<void> _selectImage(AppState app, String env, String version,
    {bool github = false}) async {
  final dir = await Directory.systemTemp.createTemp('mcrm_wifi_test_');
  app.applicationSupportDirectory = () async => dir;
  await app.initServices();
  final bytes = Uint8List.fromList('a firmware image'.codeUnits);
  final entry = github
      ? await app.library!.importBytes(bytes,
          env: env,
          version: version,
          origin: 'github',
          fileName: '$env-$version.bin')
      : await app.importLocalImage(bytes,
          fileName: '$env-$version.bin', env: env, version: version);
  await app.selectLibraryEntryForUpdate(entry);
}

String _sha16(Uint8List bytes) =>
    bytesToHex(AppState.sha256List(bytes).sublist(0, 8));

List<int> _le16(int v) => [v & 0xFF, (v >> 8) & 0xFF];
List<int> _le32(int v) =>
    [v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF, (v >> 24) & 0xFF];

List<int> _identityBody({
  required int targetId,
  required int slotSize,
  required int features,
  required List<int> sha,
  int maxLiteral = 173,
  String version = 'v1',
}) {
  final ver = List<int>.filled(32, 0);
  final name = version.codeUnits;
  ver.setRange(0, name.length > 32 ? 32 : name.length, name);
  return [
    otaWireVersion,
    ..._le32(targetId),
    ..._le32(slotSize),
    ..._le16(maxLiteral),
    ..._le32(features),
    ...ver,
    ...sha,
  ];
}

Uint8List _infoReport({
  required int targetId,
  required int slotSize,
  required int features,
  required List<int> sha,
}) =>
    buildOp(otaOpInfoReport, body: [
      ..._identityBody(
          targetId: targetId, slotSize: slotSize, features: features, sha: sha),
    ]);

Uint8List _statusReport({
  required int targetId,
  required int slotSize,
  required int features,
  required List<int> sha,
}) =>
    buildOp(otaOpStatusReport, body: [
      ..._identityBody(
          targetId: targetId, slotSize: slotSize, features: features, sha: sha),
      ..._le32(0),
      0,
      0,
      ..._le32(0),
      ..._le32(0),
      ..._le16(0),
      0,
      ..._le16(0),
    ]);

Uint8List _metaHashReport(int size, List<int> sha) =>
    buildOp(otaOpBlockHashReport, body: [
      ..._le32(size),
      0,
      0,
      ...List<int>.filled(blockHashMaxSegments * 8, 0),
      ...sha,
    ]);

Uint8List _findReport(List<int> offsets) =>
    buildOp(otaOpBlockFindReport, body: [
      offsets.length,
      for (final off in offsets) ...[1, ..._le32(off)],
    ]);

/// Answer the OP_INFO handshake on the fake link, so a probe does not wait
/// out the capability timeout.
void _answerNodeInfo(AppState app, int targetId) {
  final link = app.link as FakeDeviceLink;
  link.binaryRequestHandler = (contact, req, tag) async {
    if (req.length < 2 || req[0] != reqTypeOta) return;
    final frame = unwrapFrame(Uint8List.fromList(req.sublist(
        2, 2 + (req[1] > req.length - 2 ? req.length - 2 : req[1]))));
    if (frame == null || frame.length < 3 || frame[2] != otaOpInfo) return;
    final ver = Uint8List(32);
    final name = utf8.encode('v1.18.0');
    ver.setRange(0, name.length, name);
    List<int> le32(int v) =>
        [v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF, (v >> 24) & 0xFF];
    List<int> le16(int v) => [v & 0xFF, (v >> 8) & 0xFF];
    final report = buildOp(otaOpInfoReport, body: [
      otaWireVersion,
      ...le32(targetId),
      ...le32(0x200000),
      ...le16(173),
      ...le32(otaFeatDelta | otaFeatApply),
      ...ver,
      ...Uint8List(32),
    ]);
    link.simulatePush(Uint8List.fromList([
      pushCodeBinaryResponse,
      0,
      ...contact.publicKey.sublist(0, 6),
      tag & 0xFF,
      (tag >> 8) & 0xFF,
      (tag >> 16) & 0xFF,
      (tag >> 24) & 0xFF,
      ...report,
    ]));
  };
}

class _FakeOpsHttp extends http.BaseClient {
  final String statusLine;
  final String? preStageStatusLine;
  final List<int> Function(Uint8List frame)? onQuery;
  final List<Uint8List> queryFrames = [];
  int opsCalls = 0;
  int stageCalls = 0;

  _FakeOpsHttp(this.statusLine, {this.preStageStatusLine, this.onQuery});

  http.StreamedResponse _text(String body, [int code = 200]) =>
      http.StreamedResponse(Stream.value(utf8.encode(body)), code);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    if (request.method == 'GET' && path == '/ota/status') {
      return _text(
          stageCalls == 0 ? (preStageStatusLine ?? statusLine) : statusLine);
    }
    if (request.method == 'POST' && path == '/ota/stage') {
      stageCalls++;
      return _text('OK - staging armed (size=16) token=deadbeef');
    }
    if (request.method == 'POST' && path == '/ota/ops') {
      opsCalls++;
      return _text('next=3\n$statusLine');
    }
    if (request.method == 'POST' && path == '/ota/query') {
      final body = request is http.Request ? request.body : '';
      final frameHex = Uri.splitQueryString(body)['frame'];
      final frame = frameHex == null ? null : decodeHexBytes(frameHex);
      final handler = onQuery;
      if (frame == null || handler == null) {
        return _text('Err - query not found', 404);
      }
      queryFrames.add(frame);
      return _text(encodeHexBytes(handler(frame)));
    }
    return _text('OK');
  }
}

class _Fake404Http extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    return http.StreamedResponse(Stream.value(utf8.encode('not found')), 404);
  }
}

/// ElegantOTA consumes the multipart body, writes the image, reboots, and
/// never answers.
class _RebootUploadHttp extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.method == 'GET' && request.url.path == '/update/identity') {
      return http.StreamedResponse(
        Stream.value(utf8.encode('{"id":"Roof","hardware":"ESP32"}')),
        200,
      );
    }
    if (request.method == 'POST' && request.url.path == '/update') {
      await request.finalize().drain<void>();
      return Completer<http.StreamedResponse>().future;
    }
    return http.StreamedResponse(Stream.value(utf8.encode('OK')), 200);
  }
}

/// Serves a session that is already staging [stagedSize] bytes before the app
/// arrives, so a retry can resume it.
class _StagingOpsHttp extends http.BaseClient {
  _StagingOpsHttp({
    required this.stagedSize,
    this.failFirstOps = false,
    this.alwaysFailOps = false,
    this.failFirstPoll = false,
    this.stallPoll = false,
  });

  final int stagedSize;
  final bool failFirstOps;
  final bool alwaysFailOps;
  final bool failFirstPoll;
  final bool stallPoll;
  int abortCalls = 0;
  int stageCalls = 0;
  int opsCalls = 0;
  int pollCalls = 0;

  http.StreamedResponse _text(String body, [int code = 200]) =>
      http.StreamedResponse(Stream.value(utf8.encode(body)), code);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    if (request.method == 'GET' && path == '/ota/status') {
      if (stageCalls > 0) {
        pollCalls++;
        if (failFirstPoll && pollCalls == 1) {
          return _text('status unavailable', 500);
        }
      }
      final state =
          stageCalls == 0 ? 'staging' : (stallPoll ? 'staging' : 'ready');
      final offset = stageCalls == 0 ? 8 : stagedSize;
      return _text('running=v1 sha=0000000000000000 state=$state '
          'size=$stagedSize off=$offset err=0');
    }
    if (request.method == 'POST' && path == '/ota/stage') {
      stageCalls++;
      return _text('OK - staging armed (size=$stagedSize) token=deadbeef');
    }
    if (request.method == 'POST' && path == '/ota/ops') {
      opsCalls++;
      if (alwaysFailOps || (failFirstOps && opsCalls == 1)) {
        return _text('Err - link dropped', 500);
      }
      return _text('next=3\nrunning=v1 sha=0000000000000000 state=ready '
          'size=$stagedSize off=$stagedSize err=0');
    }
    if (request.method == 'POST' && path == '/ota/abort') {
      abortCalls++;
      return _text('OK - aborted');
    }
    return _text('OK');
  }
}

void main() {
  test('a stock repeater falls back to WiFi only when its board is known',
      () async {
    final app = await _appWithFlow({
      'ota status': 'Unknown command',
      'board': 'Heltec V3',
    });
    app.catalog = catalog([
      release('v1.1.0', images: [asset('heltec_v3', 'v1.1.0')])
    ]);
    await app.probe();
    expect(app.nodeStatus, isNull);
    expect(app.wifiOnlyMode, isTrue);
    expect(app.stockBoardEnvironment, 'heltec_v3');
    expect(app.wifiUploadSupported, isTrue);
    expect(app.onlineFetchSupported, isFalse);
    expect(app.probeError, contains('WiFi update'));
  });

  test('a stock repeater with an unknown board keeps WiFi hidden', () async {
    final app = await _appWithFlow({
      'ota status': 'Unknown command',
      'board': 'Unlisted board',
    });
    app.catalog = catalog([
      release('v1.1.0', images: [asset('heltec_v3', 'v1.1.0')])
    ]);
    await app.probe();
    expect(app.wifiOnlyMode, isTrue);
    expect(esp32EnvironmentForBoard(app.boardReply!, ['heltec_v3']), isNull);
    expect(app.wifiUploadSupported, isFalse);
  });

  test('a non-ESP32 fork repeater does not offer WiFi', () async {
    final app = await _appWithFlow({});
    const env = 't1000e_repeater_ota';
    app.catalog = catalog([
      release('v1.19.0', images: [asset(env, 'v1.19.0')]),
    ]);
    app.nodeInfo = nodeInfo(
        targetId: targetIdForEnvironment(env),
        slotSize: 393216,
        features: otaFeatDelta | otaFeatApply | otaFeatBlockHash);
    expect(app.detectedBoard, env);
    expect(app.wifiOpsSupported, isFalse);
    expect(app.wifiUploadSupported, isFalse);
  });

  test('a stock T1000-E board is not treated as an ESP32 WiFi board', () async {
    final app = await _appWithFlow({
      'ota status': 'Unknown command',
      'board': 'T1000-E',
    });
    app.catalog = catalog([
      release('v1.19.0', images: [asset('t1000e_repeater_ota', 'v1.19.0')]),
    ]);
    await app.probe();
    expect(app.wifiOnlyMode, isTrue);
    expect(app.stockBoardEnvironment, isNull);
    expect(app.wifiUploadSupported, isFalse);
  });

  test('observer gating uses the feature bit and read-only WiFi facts',
      () async {
    final app = await _appWithFlow({
      'ota status': nodeStatus().running.isNotEmpty
          ? 'running=v1.1.0 sha=2979666babcfc001 state=idle size=0 off=0 err=0'
          : '',
    });
    const env = 'xiao_s3_wio_repeater_observer';
    app.nodeInfo = nodeInfo(
        targetId: targetIdForEnvironment(env),
        features: otaFeatDelta |
            otaFeatApply |
            otaFeatBlockHash |
            otaFeatOnlineFetch);
    expect(app.onlineFetchSupported, isTrue);
    expect(app.wifiUploadSupported, isTrue);
    expect(app.wifiLanAvailable, isFalse);
    app.wifiLink = WifiLinkState.connected;
    expect(app.wifiLanAvailable, isTrue);
    app.wifiLink = WifiLinkState.disconnected;
    app.wifiSsid = 'My Network';
    expect(app.wifiLanAvailable, isTrue);
  });

  test('online fetch needs the selected release to match the node board',
      () async {
    final app = await _appWithFlow({});
    const env = 'xiao_s3_wio_repeater_observer';
    app.nodeInfo = nodeInfo(
        targetId: targetIdForEnvironment(env),
        features: otaFeatDelta | otaFeatApply | otaFeatOnlineFetch);
    await _selectImage(app, env, 'v1.18.0-r4', github: true);
    expect(app.selectedVersionToken, '1.18.0-r4');
    expect(app.selectedSha256, isNotNull);
    expect(app.onlineFetchBoardMatches, isTrue);
    expect(app.onlineFetchReady, isTrue);
  });

  test('a manually imported image cannot use online fetch', () async {
    final app = await _appWithFlow({});
    const env = 'xiao_s3_wio_repeater_observer';
    app.nodeInfo = nodeInfo(
        targetId: targetIdForEnvironment(env),
        features: otaFeatDelta | otaFeatApply | otaFeatOnlineFetch);
    await _selectImage(app, env, 'v1.18.0-r4');
    expect(app.onlineFetchSupported, isTrue);
    expect(app.onlineFetchSelectionIsRelease, isFalse);
    expect(app.onlineFetchReady, isFalse);
  });

  test('WiFi update dispatches before the LoRa radio plan is checked',
      () async {
    final version = 'v1.18.0-r4';
    final prefix = _sha16(Uint8List.fromList('a firmware image'.codeUnits));
    final app = await _appWithFlow({
      'start ota': 'Started: http://192.168.4.1/update',
      'ota status':
          'running=$version sha=$prefix state=idle size=0 off=0 err=0',
      'ver': '$version (Build: today)',
    });
    app.nodeInfo = nodeInfo();
    await _selectImage(app, 'xiao_s3_wio', version);
    app.setOtaMethod(OtaMethod.wifi);
    app.wifiConnectorFactory = FakeWifiConnector();
    app.wifiClientFactory =
        WifiOtaClient(client: _FakeHttp('{"id":"Roof","hardware":"ESP32"}'));
    final client = app.client as _ScriptedClient;

    await app.runUpdate(version: version);
    expect(client.commands, contains('start ota'));
    expect(app.updatePhase, UpdatePhase.done);
    expect(app.verifyMatched, isTrue);
    expect(app.verificationLevel, VerificationLevel.hash);
  });

  test('an unreachable hotspot joins once and keeps the page address',
      () async {
    const version = 'v1.18.0-r4';
    final prefix = _sha16(Uint8List.fromList('a firmware image'.codeUnits));
    final app = await _appWithFlow({
      'start ota': 'Started: http://192.168.4.1/update',
      'ota status':
          'running=$version sha=$prefix state=idle size=0 off=0 err=0',
      'ver': '$version (Build: today)',
    });
    app.nodeInfo = nodeInfo();
    await _selectImage(app, 'xiao_s3_wio', version);
    app.setOtaMethod(OtaMethod.wifi);
    final connector = FakeWifiConnector();
    app.wifiConnectorFactory = connector;
    app.wifiClientFactory = WifiOtaClient(
        client:
            _FakeHttp('{"id":"Roof","hardware":"ESP32"}', failFirstGet: true));

    await app.runUpdate(version: version);
    expect(connector.joined, ['MeshCore-OTA']);
    expect(app.updatePhase, UpdatePhase.done);
    expect(connector.left, isTrue);
    expect(app.wifiOtaUrl, Uri.parse('http://192.168.4.1/update'));
  });

  test('a stored network that fell back to the hotspot still joins it',
      () async {
    const version = 'v1.18.0-r4';
    final prefix = _sha16(Uint8List.fromList('a firmware image'.codeUnits));
    final app = await _appWithFlow({
      'start ota': 'Started: http://192.168.4.1/update',
      'ota status':
          'running=$version sha=$prefix state=idle size=0 off=0 err=0',
      'ver': '$version (Build: today)',
    });
    // Read-only facts say LAN, but start ota answered from the fixed hotspot
    // gateway, so the app must join MeshCore-OTA anyway.
    app.nodeInfo =
        nodeInfo(features: otaFeatDelta | otaFeatApply | otaFeatOnlineFetch);
    app.wifiLink = WifiLinkState.connected;
    await _selectImage(app, 'xiao_s3_wio', version);
    app.setOtaMethod(OtaMethod.wifi);
    expect(app.wifiMode, WifiUploadMode.lan);
    final connector = FakeWifiConnector();
    app.wifiConnectorFactory = connector;
    app.wifiClientFactory = WifiOtaClient(
        client:
            _FakeHttp('{"id":"Roof","hardware":"ESP32"}', failFirstGet: true));

    await app.runUpdate(version: version);
    expect(connector.joined, [wifiHotspotSsid]);
    expect(app.updatePhase, UpdatePhase.done);
    expect(connector.left, isTrue);
  });

  test('a healthy Bluetooth link is kept after joining the hotspot', () async {
    const version = 'v1.18.0-r4';
    final prefix = _sha16(Uint8List.fromList('a firmware image'.codeUnits));
    final app = await _appWithFlow({
      'start ota': 'Started: http://192.168.4.1/update',
      'ota status':
          'running=$version sha=$prefix state=idle size=0 off=0 err=0',
      'ver': '$version (Build: today)',
    });
    app.nodeInfo = nodeInfo();
    await _selectImage(app, 'xiao_s3_wio', version);
    app.setOtaMethod(OtaMethod.wifi);
    app.transportKind = 'ble';
    final link = app.link;
    final connector = FakeWifiConnector();
    app.wifiConnectorFactory = connector;
    app.wifiClientFactory = WifiOtaClient(
        client:
            _FakeHttp('{"id":"Roof","hardware":"ESP32"}', failFirstGet: true));

    await app.runUpdate(version: version);
    expect(connector.joined, [wifiHotspotSsid]);
    expect(identical(app.link, link), isTrue);
    expect(app.updatePhase, UpdatePhase.done);
    expect(connector.left, isTrue);
  });

  test('a hotspot join reports a companion link that did not return', () async {
    const version = 'v1.18.0-r4';
    final prefix = _sha16(Uint8List.fromList('a firmware image'.codeUnits));
    final app = await _appWithFlow({
      'start ota': 'Started: http://192.168.4.1/update',
      'ota status':
          'running=$version sha=$prefix state=idle size=0 off=0 err=0',
    });
    app.nodeInfo = nodeInfo();
    await _selectImage(app, 'xiao_s3_wio', version);
    app.setOtaMethod(OtaMethod.wifi);
    final connector = FakeWifiConnector();
    app.wifiConnectorFactory = connector;
    app.tcpLinkFactory = (_, __) => throw StateError('no link');
    app.wifiClientFactory = WifiOtaClient(
        client:
            _FakeHttp('{"id":"Roof","hardware":"ESP32"}', failFirstGet: true));

    await expectLater(
      app.runUpdate(version: version),
      throwsA(isA<UpdateFlowException>().having((e) => e.message, 'message',
          contains('companion link did not come back'))),
    );
    expect(connector.joined, [wifiHotspotSsid]);
    expect(connector.left, isTrue,
        reason: 'a failed preflight must release the hotspot binding');
    expect(app.updatePhase, UpdatePhase.failed);
  });

  test('a denied hotspot join explains the permission', () async {
    const version = 'v1.18.0-r4';
    final prefix = _sha16(Uint8List.fromList('a firmware image'.codeUnits));
    final app = await _appWithFlow({
      'start ota': 'Started: http://192.168.4.1/update',
      'ota status':
          'running=$version sha=$prefix state=idle size=0 off=0 err=0',
    });
    app.nodeInfo = nodeInfo();
    await _selectImage(app, 'xiao_s3_wio', version);
    app.setOtaMethod(OtaMethod.wifi);
    app.wifiConnectorFactory = FakeWifiConnector(result: WifiJoinResult.denied);
    app.wifiClientFactory = WifiOtaClient(
        client:
            _FakeHttp('{"id":"Roof","hardware":"ESP32"}', failFirstGet: true));

    await expectLater(
      app.runUpdate(version: version),
      throwsA(isA<UpdateFlowException>().having(
          (e) => e.message, 'message', contains('Allow nearby devices'))),
    );
    expect(app.updatePhase, UpdatePhase.failed);
  });

  test('a missing hotspot is reported by name', () async {
    const version = 'v1.18.0-r4';
    final prefix = _sha16(Uint8List.fromList('a firmware image'.codeUnits));
    final app = await _appWithFlow({
      'start ota': 'Started: http://192.168.4.1/update',
      'ota status':
          'running=$version sha=$prefix state=idle size=0 off=0 err=0',
    });
    app.nodeInfo = nodeInfo();
    await _selectImage(app, 'xiao_s3_wio', version);
    app.setOtaMethod(OtaMethod.wifi);
    app.wifiConnectorFactory =
        FakeWifiConnector(result: WifiJoinResult.unavailable);
    app.wifiClientFactory = WifiOtaClient(
        client:
            _FakeHttp('{"id":"Roof","hardware":"ESP32"}', failFirstGet: true));

    await expectLater(
      app.runUpdate(version: version),
      throwsA(isA<UpdateFlowException>()
          .having((e) => e.message, 'message', contains('was not found'))),
    );
    expect(app.updatePhase, UpdatePhase.failed);
  });

  test('a stock WiFi update proves only the version, not the image hash',
      () async {
    const version = 'v1.18.0-r4';
    final app = await _appWithFlow({
      'start ota': 'Started: http://192.168.4.1/update',
      'ota status': 'Unknown command',
      'ver': '$version (Build: today)',
    });
    app.wifiOnlyMode = true;
    app.stockBoardEnvironment = 'xiao_s3_wio';
    await _selectImage(app, 'xiao_s3_wio', version);
    app.setOtaMethod(OtaMethod.wifi);
    app.wifiClientFactory =
        WifiOtaClient(client: _FakeHttp('{"id":"Roof","hardware":"ESP32"}'));

    await app.runUpdate(version: version);
    expect(app.updatePhase, UpdatePhase.done);
    expect(app.verifyMatched, isTrue);
    expect(app.verificationLevel, VerificationLevel.versionOnly);
  });

  test('online download dispatches to ready to apply without a local upload',
      () async {
    const env = 'xiao_s3_wio_repeater_observer';
    const version = 'v1.18.0-r4';
    final app = await _appWithFlow({
      'ota status':
          'running=v1.18.0 sha=2979666babcfc001 state=idle size=0 off=0 err=0',
      'ota status:ready': 'true',
      'ota status:readyLine':
          'running=$version sha=2979666babcfc001 state=ready size=1024 off=1024 err=0',
      'ota fetch ver': 'OK - online version set ver=$version',
      'ota fetch sha': 'OK - online sha set sha=12345678',
      'ota fetch start': 'OK - online fetch armed ver=$version',
      'ota net': 'net=ready ver=$version sha=12345678 got=1024 size=1024 err=0',
    });
    app.nodeInfo = nodeInfo(
        targetId: targetIdForEnvironment(env),
        features: otaFeatDelta | otaFeatApply | otaFeatOnlineFetch);
    await _selectImage(app, env, version, github: true);
    app.setOtaMethod(OtaMethod.onlineFetch);

    await app.runUpdate(version: version);
    final client = app.client as _ScriptedClient;
    expect(client.commands, contains('ota fetch ver 1.18.0-r4'));
    expect(client.commands, contains('ota fetch start'));
    expect(client.commands, isNot(contains('start ota')));
    expect(app.updatePhase, UpdatePhase.readyToApply);
    expect(app.onlineNetStatus?.phase, WifiNetPhase.ready);
  });

  test('online download saves a resume plan and clears it after the apply',
      () async {
    const env = 'xiao_s3_wio_repeater_observer';
    const version = 'v1.18.0-r4';
    final bytes = Uint8List.fromList('a firmware image'.codeUnits);
    final prefix = _sha16(bytes);
    final sha = bytesToHex(AppState.sha256List(bytes));
    final app = await _appWithFlow({
      'ota status':
          'running=v1.18.0 sha=2979666babcfc001 state=idle size=0 off=0 err=0',
      'ota status:ready': 'true',
      'ota status:readyLine':
          'running=$version sha=$prefix state=ready size=16 off=16 err=0',
      'ota fetch ver': 'OK - online version set ver=$version',
      'ota fetch sha': 'OK - online sha set sha=$sha',
      'ota fetch start': 'OK - online fetch armed ver=$version',
      'ota net':
          'net=ready ver=$version sha=${sha.substring(0, 8)} got=16 size=16 err=0',
      'ota apply': 'OK - applied, rebooting',
    });
    app.nodeInfo = nodeInfo(
        targetId: targetIdForEnvironment(env),
        features: otaFeatDelta | otaFeatApply | otaFeatOnlineFetch);
    await _selectImage(app, env, version, github: true);
    app.setOtaMethod(OtaMethod.onlineFetch);

    await app.runUpdate(version: version);

    expect(app.updatePhase, UpdatePhase.readyToApply);
    expect(app.resumePlan, isNotNull);
    expect(app.resumePlan!.onlineFetch, isTrue);
    expect(app.resumePlan!.frames, isEmpty);
    expect(app.resumePlan!.imageSha256, sha);
    expect(app.resumePlan!.imageSize, 16);
    expect(app.resumePlan!.version, version);
    expect(app.resumePlan!.targetId, targetIdForEnvironment(env));
    final loaded = await app.resumeStore!.load();
    expect(loaded?.onlineFetch, isTrue);
    expect(loaded?.imageSha256, sha);

    await app.applyAndVerify(expectedVersion: version);

    expect(app.verifyMatched, isTrue);
    expect(app.updatePhase, UpdatePhase.done);
    expect(app.resumePlan, isNull);
    expect(await app.resumeStore!.load(), isNull);
  });

  test('a lost connection after a download recovers through the saved plan',
      () async {
    const env = 'xiao_s3_wio_repeater_observer';
    const version = 'v1.18.0-r4';
    final bytes = Uint8List.fromList('a firmware image'.codeUnits);
    final prefix = _sha16(bytes);
    final sha = bytesToHex(AppState.sha256List(bytes));
    final first = await _appWithFlow({
      'ota status':
          'running=v1.18.0 sha=2979666babcfc001 state=idle size=0 off=0 err=0',
      'ota status:ready': 'true',
      'ota status:readyLine':
          'running=$version sha=$prefix state=ready size=16 off=16 err=0',
      'ota fetch ver': 'OK - online version set ver=$version',
      'ota fetch sha': 'OK - online sha set sha=$sha',
      'ota fetch start': 'OK - online fetch armed ver=$version',
      'ota net':
          'net=ready ver=$version sha=${sha.substring(0, 8)} got=16 size=16 err=0',
    });
    first.nodeInfo = nodeInfo(
        targetId: targetIdForEnvironment(env),
        features: otaFeatDelta | otaFeatApply | otaFeatOnlineFetch);
    await _selectImage(first, env, version, github: true);
    first.setOtaMethod(OtaMethod.onlineFetch);
    await first.runUpdate(version: version);
    expect(first.updatePhase, UpdatePhase.readyToApply);
    final storePath = first.resumeStore!.file.path;

    // A fresh app state (the connection and the in-memory phase are gone)
    // with only the saved plan and no local image bytes.
    final app = await _appWithFlow({
      'ota status':
          'running=$version sha=$prefix state=idle size=0 off=0 err=0',
      'ota apply': 'OK - applied, rebooting',
    });
    app.contacts = [contact('Roof')];
    app.resumeStore = ResumeStore(File(storePath));
    app.resumePlan = await app.resumeStore!.load();
    expect(app.resumePlan?.onlineFetch, isTrue);
    expect(app.selectedImage, isNull);
    var stagedChecked = false;
    app.resumeControllerFactory = (plan) => ResumeController(
          plan: plan,
          connect: () async => null,
          findContact: (_) => contact('Roof'),
          login: (_, __) async => (ok: true, admin: true),
          restoreSelection: app.restoreResumeSelection,
          nodeInfo: (_) async =>
              nodeInfo(targetId: plan.targetId, runningSha256: Uint8List(32)),
          status: (_) async => nodeStatus(
              state: OtaPhase.ready, size: 16, offset: 16, shaPrefix: prefix),
          nextExpected: (_) async => null,
          nodeStatus: (_) async => null,
          verifyStaged: (_, __) async {
            stagedChecked = true;
            return 'must not be checked';
          },
        );

    await app.prepareResume(password: 'pw');

    expect(app.resumeCheck, ResumeCheck.readyToApply);
    expect(stagedChecked, isFalse);
    expect(app.selectedImage, isNull);
    expect(app.selectedSha256, sha);
    expect(app.selectedImageSize, 16);
    expect(app.selectedVersion, version);

    app.finishResumeApply();
    expect(app.updatePhase, UpdatePhase.readyToApply);
    expect(app.otaMethod, OtaMethod.onlineFetch);

    await app.applyAndVerify(expectedVersion: version);

    expect(app.verifyMatched, isTrue);
    expect(app.updatePhase, UpdatePhase.done);
    expect(app.resumePlan, isNull);
    expect(await app.resumeStore!.load(), isNull);
    final client = app.client as _ScriptedClient;
    expect(client.commands, contains('ota apply'));
    expect(client.commands, isNot(contains('ota fetch start')));
  });

  test('a lost status reply while polling a download recovers without abort',
      () async {
    const env = 'xiao_s3_wio_repeater_observer';
    const version = 'v1.18.0-r4';
    final bytes = Uint8List.fromList('a firmware image'.codeUnits);
    final prefix = _sha16(bytes);
    final sha = bytesToHex(AppState.sha256List(bytes));
    final app = await _appWithFlow({
      'ota status':
          'running=v1.18.0 sha=2979666babcfc001 state=idle size=0 off=0 err=0',
      'ota status:ready': 'true',
      'ota status:readyLine':
          'running=$version sha=$prefix state=ready size=16 off=16 err=0',
      'ota fetch ver': 'OK - online version set ver=$version',
      'ota fetch sha': 'OK - online sha set sha=$sha',
      'ota fetch start': 'OK - online fetch armed ver=$version',
      'ota net':
          'net=ready ver=$version sha=${sha.substring(0, 8)} got=16 size=16 err=0',
    });
    app.nodeInfo = nodeInfo(
        targetId: targetIdForEnvironment(env),
        features: otaFeatDelta | otaFeatApply | otaFeatOnlineFetch);
    await _selectImage(app, env, version, github: true);
    app.setOtaMethod(OtaMethod.onlineFetch);
    // The ready poll in awaitReady is the second ota status read (the
    // first is the existing-staging check; the download loop polls only
    // `ota net` now). A single lost reply must be retried instead of
    // reporting the download failed.
    (app.client as _ScriptedClient).throwOnStatusCall = 2;

    await app.runUpdate(version: version);

    expect(app.updatePhase, UpdatePhase.readyToApply);
    expect(app.resumePlan?.onlineFetch, isTrue);
    final client = app.client as _ScriptedClient;
    // Existing-staging check, the thrown ready poll, and its retry.
    expect(client.statusCalls, greaterThanOrEqualTo(3));
    expect(client.commands, isNot(contains('ota abort')));
  });

  test('cancelling an online download aborts it and clears the plan', () async {
    const env = 'xiao_s3_wio_repeater_observer';
    const version = 'v1.18.0-r4';
    final sha = bytesToHex(
        AppState.sha256List(Uint8List.fromList('a firmware image'.codeUnits)));
    final app = await _appWithFlow({
      'ota status':
          'running=v1.18.0 sha=2979666babcfc001 state=idle size=0 off=0 err=0',
      'ota fetch ver': 'OK - online version set ver=$version',
      'ota fetch sha': 'OK - online sha set sha=$sha',
      'ota fetch start': 'OK - online fetch armed ver=$version',
      'ota net':
          'net=asset ver=$version sha=${sha.substring(0, 8)} got=0 size=16 err=0',
    });
    app.nodeInfo = nodeInfo(
        targetId: targetIdForEnvironment(env),
        features: otaFeatDelta | otaFeatApply | otaFeatOnlineFetch);
    await _selectImage(app, env, version, github: true);
    app.setOtaMethod(OtaMethod.onlineFetch);
    (app.client as _ScriptedClient).onCommand = (command) {
      if (command == 'ota net') app.requestCancel();
    };

    await expectLater(
      app.runUpdate(version: version),
      throwsA(isA<UpdateFlowException>()
          .having((e) => e.message, 'message', contains('was stopped'))),
    );

    final client = app.client as _ScriptedClient;
    expect(client.commands, contains('ota abort'));
    expect(app.resumePlan, isNull);
    expect(await app.resumeStore!.load(), isNull);
  });

  test('an online download falls back to status when ota net is unavailable',
      () async {
    const env = 'xiao_s3_wio_repeater_observer';
    const version = 'v1.18.0-r4';
    final app = await _appWithFlow({
      'ota status':
          'running=v1.18.0 sha=2979666babcfc001 state=idle size=0 off=0 err=0',
      'ota status:ready': 'true',
      'ota status:readyLine':
          'running=$version sha=2979666babcfc001 state=ready size=16 off=16 err=0',
      'ota fetch ver': 'OK - online version set ver=$version',
      'ota fetch sha': 'OK - online sha set sha=12345678',
      'ota fetch start': 'OK - online fetch armed ver=$version',
      'ota net': '__timeout__',
    });
    app.onlineFetchPollInterval = const Duration(milliseconds: 5);
    app.nodeInfo = nodeInfo(
        targetId: targetIdForEnvironment(env),
        features: otaFeatDelta | otaFeatApply | otaFeatOnlineFetch);
    await _selectImage(app, env, version, github: true);
    app.setOtaMethod(OtaMethod.onlineFetch);

    await app.runUpdate(version: version);

    expect(app.updatePhase, UpdatePhase.readyToApply);
    final client = app.client as _ScriptedClient;
    expect(client.commands.where((c) => c == 'ota net'), isNotEmpty);
    expect(client.statusCalls, greaterThanOrEqualTo(3));
  });

  test('stopping an online download during the poll wait aborts promptly',
      () async {
    const env = 'xiao_s3_wio_repeater_observer';
    const version = 'v1.18.0-r4';
    final app = await _appWithFlow({
      'ota status':
          'running=v1.18.0 sha=2979666babcfc001 state=idle size=0 off=0 err=0',
      'ota fetch ver': 'OK - online version set ver=$version',
      'ota fetch sha': 'OK - online sha set sha=12345678',
      'ota fetch start': 'OK - online fetch armed ver=$version',
      'ota net': 'net=asset ver=$version sha=12345678 got=0 size=16 err=0',
    });
    app.nodeInfo = nodeInfo(
        targetId: targetIdForEnvironment(env),
        features: otaFeatDelta | otaFeatApply | otaFeatOnlineFetch);
    await _selectImage(app, env, version, github: true);
    app.setOtaMethod(OtaMethod.onlineFetch);
    Timer? cancel;
    (app.client as _ScriptedClient).onCommand = (command) {
      if (command == 'ota net') {
        cancel ??= Timer(const Duration(milliseconds: 30), app.requestCancel);
      }
    };

    final sw = Stopwatch()..start();
    await expectLater(
      app.runUpdate(version: version),
      throwsA(isA<UpdateFlowException>()
          .having((e) => e.message, 'message', contains('was stopped'))),
    );
    sw.stop();
    cancel?.cancel();

    expect(sw.elapsedMilliseconds, lessThan(1000));
    expect((app.client as _ScriptedClient).commands, contains('ota abort'));
    expect(app.resumePlan, isNull);
  });

  test('a fresh sign-in finds a verified staged image ready to apply',
      () async {
    const env = 'xiao_s3_wio_repeater_observer';
    const version = 'v1.18.0-r4';
    final app = await _appWithFlow({
      'ota status':
          'running=v1.18.0 sha=2979666babcfc001 state=ready size=16 off=16 err=0',
      'get radio': '__timeout__',
      'radio2 status': '__timeout__',
    });
    _answerNodeInfo(app, targetIdForEnvironment(env));
    await _selectImage(app, env, version, github: true);

    await app.probe();

    expect(app.probeError, isNull);
    expect(app.nodeStatus?.state, OtaPhase.ready);
    // The follow-up CLI reads timed out without derailing the sign-in.
    expect(app.nodePreset, isNull);
    expect(app.radio2Enabled, isNull);
    expect(app.updatePhase, UpdatePhase.readyToApply);
    expect(
        app.log.join('\n'), contains('already holds a verified staged image'));
    final client = app.client as _ScriptedClient;
    expect(client.commands, isNot(contains('ota abort')));
  });

  test('a fresh sign-in ignores a ready staging of a different size', () async {
    const env = 'xiao_s3_wio_repeater_observer';
    const version = 'v1.18.0-r4';
    final app = await _appWithFlow({
      'ota status':
          'running=v1.18.0 sha=2979666babcfc001 state=ready size=999 off=999 err=0',
    });
    _answerNodeInfo(app, targetIdForEnvironment(env));
    await _selectImage(app, env, version, github: true);

    await app.probe();

    expect(app.probeError, isNull);
    expect(app.nodeStatus?.state, OtaPhase.ready);
    expect(app.updatePhase, UpdatePhase.idle);
  });

  test('a fresh sign-in leaves a staging node untouched', () async {
    const env = 'xiao_s3_wio_repeater_observer';
    const version = 'v1.18.0-r4';
    final app = await _appWithFlow({
      'ota status':
          'running=v1.18.0 sha=2979666babcfc001 state=staging size=16 off=8 err=0',
    });
    _answerNodeInfo(app, targetIdForEnvironment(env));
    await _selectImage(app, env, version, github: true);

    await app.probe();

    expect(app.probeError, isNull);
    expect(app.nodeStatus?.state, OtaPhase.staging);
    expect(app.updatePhase, UpdatePhase.idle);
    final client = app.client as _ScriptedClient;
    expect(client.commands, isNot(contains('ota abort')));
  });

  test('a fresh sign-in recovers a downloaded image from the saved plan',
      () async {
    const env = 'xiao_s3_wio_repeater_observer';
    const version = 'v1.18.0-r4';
    final sha = bytesToHex(
        AppState.sha256List(Uint8List.fromList('a firmware image'.codeUnits)));
    final app = await _appWithFlow({
      'ota status':
          'running=v1.18.0 sha=2979666babcfc001 state=ready size=16 off=16 err=0',
    });
    _answerNodeInfo(app, targetIdForEnvironment(env));
    app.resumePlan = ResumePlan(
      createdAt: 1,
      targetPublicKeyHex: contact('Roof').publicKeyHex,
      targetName: 'Roof',
      imageSha256: sha,
      imageSize: 16,
      version: version,
      targetId: targetIdForEnvironment(env),
      runningSha256: '',
      frames: const [],
      radioMode: 0,
      radioPreset: null,
      radioDurationMinutes: 10,
      enabledRadio2ForUpdate: false,
      manualRoutePath: '',
      transportKind: 'tcp',
      tcpHost: '127.0.0.1',
      tcpPort: 5000,
      bleDeviceId: null,
      onlineFetch: true,
    );

    await app.probe();

    expect(app.probeError, isNull);
    expect(app.updatePhase, UpdatePhase.readyToApply);
    expect(app.otaMethod, OtaMethod.onlineFetch);
    expect(app.selectedImage, isNull);
    expect(app.selectedSha256, sha);
    expect(app.selectedImageSize, 16);
    expect(app.selectedVersion, version);
  });

  test(
      'a fresh sign-in does not offer a staging the saved plan says is '
      'a different image of the same size', () async {
    const env = 'xiao_s3_wio_repeater_observer';
    const version = 'v1.18.0-r4';
    // The selection is 'a firmware image'; the saved plan describes a
    // different 16-byte image staged on this repeater.
    final otherSha = bytesToHex(
        AppState.sha256List(Uint8List.fromList('b firmware image'.codeUnits)));
    final app = await _appWithFlow({
      'ota status':
          'running=v1.18.0 sha=2979666babcfc001 state=ready size=16 off=16 err=0',
    });
    _answerNodeInfo(app, targetIdForEnvironment(env));
    await _selectImage(app, env, version, github: true);
    app.resumePlan = ResumePlan(
      createdAt: 1,
      targetPublicKeyHex: contact('Roof').publicKeyHex,
      targetName: 'Roof',
      imageSha256: otherSha,
      imageSize: 16,
      version: version,
      targetId: targetIdForEnvironment(env),
      runningSha256: '',
      frames: const [],
      radioMode: 0,
      radioPreset: null,
      radioDurationMinutes: 10,
      enabledRadio2ForUpdate: false,
      manualRoutePath: '',
      transportKind: 'tcp',
      tcpHost: '127.0.0.1',
      tcpPort: 5000,
      bleDeviceId: null,
      onlineFetch: true,
    );

    await app.probe();

    expect(app.probeError, isNull);
    expect(app.nodeStatus?.state, OtaPhase.ready);
    expect(app.updatePhase, UpdatePhase.idle);
    expect(app.log.join('\n'),
        isNot(contains('already holds a verified staged image')));
  });

  test('an online download keeps a verified staging of the selected size',
      () async {
    const env = 'xiao_s3_wio_repeater_observer';
    const version = 'v1.18.0-r4';
    final app = await _appWithFlow({
      'ota status':
          'running=v1.18.0 sha=2979666babcfc001 state=ready size=16 off=16 err=0',
    });
    app.nodeInfo = nodeInfo(
        targetId: targetIdForEnvironment(env),
        features: otaFeatDelta | otaFeatApply | otaFeatOnlineFetch);
    await _selectImage(app, env, version, github: true);
    app.setOtaMethod(OtaMethod.onlineFetch);

    await app.runUpdate(version: version);

    expect(app.updatePhase, UpdatePhase.readyToApply);
    expect(app.resumePlan?.onlineFetch, isTrue);
    final client = app.client as _ScriptedClient;
    expect(client.commands, isNot(contains('ota fetch start')));
    expect(client.commands, isNot(contains('ota abort')));
  });

  test('an online download clears a stranded staging before downloading',
      () async {
    const env = 'xiao_s3_wio_repeater_observer';
    const version = 'v1.18.0-r4';
    final bytes = Uint8List.fromList('a firmware image'.codeUnits);
    final prefix = _sha16(bytes);
    final sha = bytesToHex(AppState.sha256List(bytes));
    final app = await _appWithFlow({
      'ota status':
          'running=v1.18.0 sha=2979666babcfc001 state=staging size=16 off=8 err=0',
      'ota status:ready': 'true',
      'ota status:readyLine':
          'running=$version sha=$prefix state=ready size=16 off=16 err=0',
      'ota fetch ver': 'OK - online version set ver=$version',
      'ota fetch sha': 'OK - online sha set sha=$sha',
      'ota fetch start': 'OK - online fetch armed ver=$version',
      'ota net':
          'net=ready ver=$version sha=${sha.substring(0, 8)} got=16 size=16 err=0',
    });
    app.nodeInfo = nodeInfo(
        targetId: targetIdForEnvironment(env),
        features: otaFeatDelta | otaFeatApply | otaFeatOnlineFetch);
    await _selectImage(app, env, version, github: true);
    app.setOtaMethod(OtaMethod.onlineFetch);

    await app.runUpdate(version: version);

    expect(app.updatePhase, UpdatePhase.readyToApply);
    final client = app.client as _ScriptedClient;
    expect(client.commands, contains('ota abort'));
    expect(client.commands, contains('ota fetch start'));
  });

  test('an online download clears a ready staging of a different size',
      () async {
    const env = 'xiao_s3_wio_repeater_observer';
    const version = 'v1.18.0-r4';
    final bytes = Uint8List.fromList('a firmware image'.codeUnits);
    final prefix = _sha16(bytes);
    final sha = bytesToHex(AppState.sha256List(bytes));
    final app = await _appWithFlow({
      'ota status':
          'running=v1.18.0 sha=2979666babcfc001 state=ready size=999 off=999 err=0',
      'ota status:ready': 'true',
      'ota status:readyLine':
          'running=$version sha=$prefix state=ready size=16 off=16 err=0',
      'ota fetch ver': 'OK - online version set ver=$version',
      'ota fetch sha': 'OK - online sha set sha=$sha',
      'ota fetch start': 'OK - online fetch armed ver=$version',
      'ota net':
          'net=ready ver=$version sha=${sha.substring(0, 8)} got=16 size=16 err=0',
    });
    app.nodeInfo = nodeInfo(
        targetId: targetIdForEnvironment(env),
        features: otaFeatDelta | otaFeatApply | otaFeatOnlineFetch);
    await _selectImage(app, env, version, github: true);
    app.setOtaMethod(OtaMethod.onlineFetch);

    await app.runUpdate(version: version);

    expect(app.updatePhase, UpdatePhase.readyToApply);
    final client = app.client as _ScriptedClient;
    expect(client.commands, contains('ota abort'));
    expect(client.commands, contains('ota fetch start'));
  });

  test(
      'an online download does not preserve a staging the saved plan '
      'describes as a different image of the same size', () async {
    const env = 'xiao_s3_wio_repeater_observer';
    const version = 'v1.18.0-r4';
    final bytes = Uint8List.fromList('a firmware image'.codeUnits);
    final prefix = _sha16(bytes);
    final sha = bytesToHex(AppState.sha256List(bytes));
    final otherSha = bytesToHex(
        AppState.sha256List(Uint8List.fromList('b firmware image'.codeUnits)));
    final app = await _appWithFlow({
      'ota status':
          'running=v1.18.0 sha=2979666babcfc001 state=ready size=16 off=16 err=0',
      'ota status:ready': 'true',
      'ota status:readyLine':
          'running=$version sha=$prefix state=ready size=16 off=16 err=0',
      'ota fetch ver': 'OK - online version set ver=$version',
      'ota fetch sha': 'OK - online sha set sha=$sha',
      'ota fetch start': 'OK - online fetch armed ver=$version',
      'ota net':
          'net=ready ver=$version sha=${sha.substring(0, 8)} got=16 size=16 err=0',
    });
    app.nodeInfo = nodeInfo(
        targetId: targetIdForEnvironment(env),
        features: otaFeatDelta | otaFeatApply | otaFeatOnlineFetch);
    await _selectImage(app, env, version, github: true);
    app.setOtaMethod(OtaMethod.onlineFetch);
    app.resumePlan = ResumePlan(
      createdAt: 1,
      targetPublicKeyHex: contact('Roof').publicKeyHex,
      targetName: 'Roof',
      imageSha256: otherSha,
      imageSize: 16,
      version: version,
      targetId: targetIdForEnvironment(env),
      runningSha256: '',
      frames: const [],
      radioMode: 0,
      radioPreset: null,
      radioDurationMinutes: 10,
      enabledRadio2ForUpdate: false,
      manualRoutePath: '',
      transportKind: 'tcp',
      tcpHost: '127.0.0.1',
      tcpPort: 5000,
      bleDeviceId: null,
      onlineFetch: true,
    );

    await app.runUpdate(version: version);

    expect(app.updatePhase, UpdatePhase.readyToApply);
    expect(app.resumePlan?.imageSha256, sha);
    final client = app.client as _ScriptedClient;
    expect(client.commands, contains('ota abort'));
    expect(client.commands, contains('ota fetch start'));
  });

  test('a WiFi page upload verifies after the reboot drops the reply',
      () async {
    const version = 'v1.18.0-r4';
    final prefix = _sha16(Uint8List.fromList('a firmware image'.codeUnits));
    final app = await _appWithFlow({
      'start ota': 'Started: http://192.168.4.1/update',
      'ota status':
          'running=$version sha=$prefix state=idle size=0 off=0 err=0',
      'ver': '$version (Build: today)',
    });
    app.nodeInfo = nodeInfo();
    await _selectImage(app, 'xiao_s3_wio', version);
    app.setOtaMethod(OtaMethod.wifi);
    app.wifiConnectorFactory = FakeWifiConnector();
    app.wifiClientFactory = WifiOtaClient(
      client: _RebootUploadHttp(),
      timeout: const Duration(milliseconds: 50),
    );

    await app.runUpdate(version: version);
    expect(app.updatePhase, UpdatePhase.done);
    expect(app.verifyMatched, isTrue);
  });

  test('an online download reports a refused firmware download', () async {
    const env = 'xiao_s3_wio_repeater_observer';
    const version = 'v1.18.0-r4';
    final app = await _appWithFlow({
      'ota status':
          'running=v1.1.0 sha=2979666babcfc001 state=error size=0 off=0 err=14',
      'ota fetch ver': 'OK - online version set ver=$version',
      'ota fetch sha': 'OK - online sha set sha=12345678',
      'ota fetch start': 'OK - online fetch armed ver=$version',
      'ota net': 'net=error ver=$version sha=12345678 got=0 size=0 err=14',
    });
    app.nodeInfo = nodeInfo(
        targetId: targetIdForEnvironment(env),
        features: otaFeatDelta | otaFeatApply | otaFeatOnlineFetch);
    await _selectImage(app, env, version, github: true);
    app.setOtaMethod(OtaMethod.onlineFetch);

    await expectLater(
      app.runUpdate(version: version),
      throwsA(isA<UpdateFlowException>().having((e) => e.message, 'message',
          contains('the firmware download was refused'))),
    );
    expect(app.updatePhase, UpdatePhase.failed);
  });

  test('method changes clear the saved update page', () async {
    final app = await _appWithFlow({});
    app.setOtaMethod(OtaMethod.wifi);
    app.wifiOtaUrl = Uri.parse('http://192.168.4.1/update');
    expect(app.wifiOtaUrl, Uri.parse('http://192.168.4.1/update'));
    app.setOtaMethod(OtaMethod.lora);
    expect(app.wifiOtaUrl, isNull);
  });

  test('WiFi ops is preferred when the fork advertises it', () async {
    final app = await _appWithFlow({});
    app.nodeInfo = nodeInfo(
      targetId: targetIdForEnvironment('xiao_s3_wio'),
      features: otaFeatDelta | otaFeatApply | otaFeatWifiOta,
    );
    expect(app.wifiOpsSupported, isTrue);
    expect(app.wifiOpsActive, isFalse);
  });

  test('WiFi ops transfer reaches ready and waits for commit', () async {
    const version = 'v1.18.0-r4';
    final prefix = _sha16(Uint8List.fromList('a firmware image'.codeUnits));
    final app = await _appWithFlow({
      'start ota': 'Started: http://192.168.4.1/update',
    });
    app.nodeInfo = nodeInfo(
      targetId: targetIdForEnvironment('xiao_s3_wio'),
      features: otaFeatDelta | otaFeatApply | otaFeatWifiOta,
    );
    await _selectImage(app, 'xiao_s3_wio', version);
    app.setOtaMethod(OtaMethod.wifi);
    app.wifiConnectorFactory = FakeWifiConnector();
    app.wifiClientFactory =
        WifiOtaClient(client: _FakeHttp('{"id":"Roof","hardware":"ESP32"}'));
    final readyLine =
        'running=$version sha=$prefix state=ready size=16 off=16 err=0';
    app.wifiOpsClientFactory =
        WifiOtaOpsClient(client: _FakeOpsHttp(readyLine));

    await app.runUpdate(version: version);
    expect(app.updatePhase, UpdatePhase.readyToApply);
    expect(app.wifiOpsActive, isTrue);
    expect(app.wifiProgress, 1.0);
  });

  test('query-capable WiFi ops diffs the running image before staging',
      () async {
    const version = 'v1.18.0-r4';
    final running = Uint8List.fromList(List<int>.generate(16, (i) => i));
    final runningSha = AppState.sha256List(running);
    final target = targetIdForEnvironment('xiao_s3_wio');
    final features = otaFeatDelta |
        otaFeatApply |
        otaFeatBlockHash |
        otaFeatStagedHash |
        otaFeatStatus |
        otaFeatPing |
        otaFeatWifiOta |
        otaFeatOpsQuery;
    final app = await _appWithFlow({
      'start ota': 'Started: http://192.168.4.1/update',
    });
    app.nodeInfo = nodeInfo(
      targetId: target,
      features: features,
      runningSha256: runningSha,
    );
    await _selectImage(app, 'xiao_s3_wio', version);
    app.offlineMode = true;
    app.setOtaMethod(OtaMethod.wifi);
    app.wifiConnectorFactory = FakeWifiConnector();
    app.wifiClientFactory =
        WifiOtaClient(client: _FakeHttp('{"id":"Roof","hardware":"ESP32"}'));
    final readyLine =
        'running=$version sha=0000000000000000 state=ready size=16 off=16 err=0';
    final idleLine =
        'running=$version sha=0000000000000000 state=idle size=0 off=0 err=0';
    final ops = _FakeOpsHttp(
      readyLine,
      preStageStatusLine: idleLine,
      onQuery: (frame) {
        final f = unwrapFrame(frame)!;
        switch (f[2]) {
          case otaOpInfo:
            return _infoReport(
                targetId: target,
                slotSize: 0x200000,
                features: features,
                sha: runningSha);
          case otaOpStatus:
            return _statusReport(
                targetId: target,
                slotSize: 0x200000,
                features: features,
                sha: runningSha);
          case otaOpBlockHash:
            return _metaHashReport(running.length, runningSha);
          case otaOpBlockFind:
            return _findReport([0]);
        }
        throw StateError('unexpected query ${f[2]}');
      },
    );
    app.wifiOpsClientFactory = WifiOtaOpsClient(client: ops);

    await app.runUpdate(version: version);
    expect(app.updatePhase, UpdatePhase.readyToApply);
    expect(app.remoteDiff, isNotNull);
    expect(app.remoteDiff!.copyBytes, 16);
    expect(ops.queryFrames, isNotEmpty);
    expect(ops.opsCalls, 1);
    expect(app.log.join('\n'), contains('bytes reused'));
  });

  test('a WiFi comparison failure reports the phase and problem', () async {
    const version = 'v1.18.0-r4';
    final target = targetIdForEnvironment('xiao_s3_wio');
    final features = otaFeatDelta |
        otaFeatApply |
        otaFeatBlockHash |
        otaFeatStagedHash |
        otaFeatStatus |
        otaFeatPing |
        otaFeatWifiOta |
        otaFeatOpsQuery;
    final app = await _appWithFlow({
      'start ota': 'Started: http://192.168.4.1/update',
    });
    app.nodeInfo = nodeInfo(targetId: target, features: features);
    await _selectImage(app, 'xiao_s3_wio', version);
    app.setOtaMethod(OtaMethod.wifi);
    app.wifiConnectorFactory = FakeWifiConnector();
    app.wifiClientFactory =
        WifiOtaClient(client: _FakeHttp('{"id":"Roof","hardware":"ESP32"}'));
    final ops = _FakeOpsHttp(
      'running=$version sha=0000000000000000 state=idle size=0 off=0 err=0',
      onQuery: (frame) {
        final f = unwrapFrame(frame)!;
        if (f[2] == otaOpInfo) {
          return _infoReport(
            targetId: target ^ 0x10,
            slotSize: 0x200000,
            features: features,
            sha: Uint8List(32),
          );
        }
        throw StateError('unexpected query ${f[2]}');
      },
    );
    app.wifiOpsClientFactory = WifiOtaOpsClient(client: ops);

    await expectLater(
      app.runUpdate(version: version),
      throwsA(isA<UpdateFlowException>()
          .having((e) => e.message, 'message', contains('node is board'))),
    );
    expect(app.updatePhase, UpdatePhase.failed);
    expect(app.wifiProblem, contains('node is board'));
  });

  test('WiFi ops reports a staged verification error', () async {
    const version = 'v1.18.0-r4';
    final prefix = _sha16(Uint8List.fromList('a firmware image'.codeUnits));
    final app = await _appWithFlow({
      'start ota': 'Started: http://192.168.4.1/update',
    });
    app.nodeInfo = nodeInfo(
      targetId: targetIdForEnvironment('xiao_s3_wio'),
      features: otaFeatDelta | otaFeatApply | otaFeatWifiOta,
    );
    await _selectImage(app, 'xiao_s3_wio', version);
    app.setOtaMethod(OtaMethod.wifi);
    app.wifiConnectorFactory = FakeWifiConnector();
    app.wifiClientFactory =
        WifiOtaClient(client: _FakeHttp('{"id":"Roof","hardware":"ESP32"}'));
    final errLine =
        'running=$version sha=$prefix state=error size=16 off=16 err=4';
    app.wifiOpsClientFactory = WifiOtaOpsClient(client: _FakeOpsHttp(errLine));

    expect(() => app.runUpdate(version: version),
        throwsA(isA<UpdateFlowException>()));
    try {
      await app.runUpdate(version: version);
    } catch (_) {}
    expect(app.wifiOpsActive, isFalse);
    expect(app.updatePhase, isNot(UpdatePhase.readyToApply));
  });

  test('WiFi ops falls back to the update page when the feature is missing',
      () async {
    const version = 'v1.18.0-r4';
    final prefix = _sha16(Uint8List.fromList('a firmware image'.codeUnits));
    final app = await _appWithFlow({
      'start ota': 'Started: http://192.168.4.1/update',
      'ota status':
          'running=$version sha=$prefix state=idle size=0 off=0 err=0',
      'ver': '$version (Build: today)',
    });
    app.nodeInfo = nodeInfo();
    await _selectImage(app, 'xiao_s3_wio', version);
    app.setOtaMethod(OtaMethod.wifi);
    app.wifiConnectorFactory = FakeWifiConnector();
    app.wifiClientFactory =
        WifiOtaClient(client: _FakeHttp('{"id":"Roof","hardware":"ESP32"}'));
    app.wifiOpsClientFactory = WifiOtaOpsClient(client: _FakeOpsHttp(''));

    await app.runUpdate(version: version);
    expect(app.updatePhase, UpdatePhase.done);
    expect(app.wifiOpsActive, isFalse);
  });

  test('WiFi ops 404 before stage falls back to the update page', () async {
    const version = 'v1.18.0-r4';
    final prefix = _sha16(Uint8List.fromList('a firmware image'.codeUnits));
    final app = await _appWithFlow({
      'start ota': 'Started: http://192.168.4.1/update',
      'ota status':
          'running=$version sha=$prefix state=idle size=0 off=0 err=0',
      'ver': '$version (Build: today)',
    });
    app.nodeInfo = nodeInfo(
      targetId: targetIdForEnvironment('xiao_s3_wio'),
      features: otaFeatDelta | otaFeatApply | otaFeatWifiOta,
    );
    await _selectImage(app, 'xiao_s3_wio', version);
    app.setOtaMethod(OtaMethod.wifi);
    app.wifiConnectorFactory = FakeWifiConnector();
    app.wifiClientFactory =
        WifiOtaClient(client: _FakeHttp('{"id":"Roof","hardware":"ESP32"}'));
    app.wifiOpsClientFactory = WifiOtaOpsClient(client: _Fake404Http());

    await app.runUpdate(version: version);
    expect(app.updatePhase, UpdatePhase.done);
    expect(app.wifiOpsActive, isFalse);
  });

  test('WiFi ops retry resumes a matching staging instead of aborting',
      () async {
    const version = 'v1.18.0-r4';
    final app = await _appWithFlow({
      'start ota': 'Started: http://192.168.4.1/update',
    });
    app.nodeInfo = nodeInfo(
      targetId: targetIdForEnvironment('xiao_s3_wio'),
      features: otaFeatDelta | otaFeatApply | otaFeatWifiOta,
    );
    await _selectImage(app, 'xiao_s3_wio', version);
    app.setOtaMethod(OtaMethod.wifi);
    app.wifiConnectorFactory = FakeWifiConnector();
    app.wifiClientFactory =
        WifiOtaClient(client: _FakeHttp('{"id":"Roof","hardware":"ESP32"}'));
    final ops = _StagingOpsHttp(stagedSize: 16);
    app.wifiOpsClientFactory = WifiOtaOpsClient(client: ops);

    await app.runUpdate(version: version);
    expect(ops.abortCalls, 0);
    expect(ops.stageCalls, 1);
    expect(app.updatePhase, UpdatePhase.readyToApply);
    expect(app.wifiOpsActive, isTrue);
  });

  test('WiFi ops retry aborts a staged image of another size', () async {
    const version = 'v1.18.0-r4';
    final app = await _appWithFlow({
      'start ota': 'Started: http://192.168.4.1/update',
    });
    app.nodeInfo = nodeInfo(
      targetId: targetIdForEnvironment('xiao_s3_wio'),
      features: otaFeatDelta | otaFeatApply | otaFeatWifiOta,
    );
    await _selectImage(app, 'xiao_s3_wio', version);
    app.setOtaMethod(OtaMethod.wifi);
    app.wifiConnectorFactory = FakeWifiConnector();
    app.wifiClientFactory =
        WifiOtaClient(client: _FakeHttp('{"id":"Roof","hardware":"ESP32"}'));
    final ops = _StagingOpsHttp(stagedSize: 999);
    app.wifiOpsClientFactory = WifiOtaOpsClient(client: ops);

    await app.runUpdate(version: version);
    expect(ops.abortCalls, 1);
  });

  test('WiFi ops resends a window whose reply was lost', () async {
    const version = 'v1.18.0-r4';
    final app = await _appWithFlow({
      'start ota': 'Started: http://192.168.4.1/update',
    });
    app.nodeInfo = nodeInfo(
      targetId: targetIdForEnvironment('xiao_s3_wio'),
      features: otaFeatDelta | otaFeatApply | otaFeatWifiOta,
    );
    await _selectImage(app, 'xiao_s3_wio', version);
    app.setOtaMethod(OtaMethod.wifi);
    app.wifiConnectorFactory = FakeWifiConnector();
    app.wifiClientFactory =
        WifiOtaClient(client: _FakeHttp('{"id":"Roof","hardware":"ESP32"}'));
    final ops = _StagingOpsHttp(stagedSize: 16, failFirstOps: true);
    app.wifiOpsClientFactory = WifiOtaOpsClient(client: ops);

    await app.runUpdate(version: version);
    expect(ops.opsCalls, 2);
    expect(app.updatePhase, UpdatePhase.readyToApply);
  });

  test('WiFi ops keeps the staging when the link stays down', () async {
    const version = 'v1.18.0-r4';
    final app = await _appWithFlow({
      'start ota': 'Started: http://192.168.4.1/update',
    });
    app.nodeInfo = nodeInfo(
      targetId: targetIdForEnvironment('xiao_s3_wio'),
      features: otaFeatDelta | otaFeatApply | otaFeatWifiOta,
    );
    await _selectImage(app, 'xiao_s3_wio', version);
    app.setOtaMethod(OtaMethod.wifi);
    app.wifiConnectorFactory = FakeWifiConnector();
    app.wifiClientFactory =
        WifiOtaClient(client: _FakeHttp('{"id":"Roof","hardware":"ESP32"}'));
    final ops = _StagingOpsHttp(stagedSize: 16, alwaysFailOps: true);
    app.wifiOpsClientFactory = WifiOtaOpsClient(client: ops);

    await expectLater(
      app.runUpdate(version: version),
      throwsA(isA<UpdateFlowException>()
          .having((e) => e.message, 'message', contains('retry to resume'))),
    );
    expect(ops.opsCalls, 3);
    expect(ops.abortCalls, 0);
    expect(app.updatePhase, UpdatePhase.failed);
  });

  test('WiFi ops retries a failed status poll during verification', () async {
    const version = 'v1.18.0-r4';
    final app = await _appWithFlow({
      'start ota': 'Started: http://192.168.4.1/update',
    });
    app.nodeInfo = nodeInfo(
      targetId: targetIdForEnvironment('xiao_s3_wio'),
      features: otaFeatDelta | otaFeatApply | otaFeatWifiOta,
    );
    await _selectImage(app, 'xiao_s3_wio', version);
    app.setOtaMethod(OtaMethod.wifi);
    app.wifiConnectorFactory = FakeWifiConnector();
    app.wifiClientFactory =
        WifiOtaClient(client: _FakeHttp('{"id":"Roof","hardware":"ESP32"}'));
    final ops = _StagingOpsHttp(stagedSize: 16, failFirstPoll: true);
    app.wifiOpsClientFactory = WifiOtaOpsClient(client: ops);

    await app.runUpdate(version: version);
    expect(ops.pollCalls, greaterThanOrEqualTo(2));
    expect(app.updatePhase, UpdatePhase.readyToApply);
    expect(app.wifiOpsActive, isTrue);
  });

  test('WiFi ops status poll honors Pause during verification', () async {
    const version = 'v1.18.0-r4';
    final app = await _appWithFlow({
      'start ota': 'Started: http://192.168.4.1/update',
    });
    app.nodeInfo = nodeInfo(
      targetId: targetIdForEnvironment('xiao_s3_wio'),
      features: otaFeatDelta | otaFeatApply | otaFeatWifiOta,
    );
    await _selectImage(app, 'xiao_s3_wio', version);
    app.setOtaMethod(OtaMethod.wifi);
    app.wifiConnectorFactory = FakeWifiConnector();
    app.wifiClientFactory =
        WifiOtaClient(client: _FakeHttp('{"id":"Roof","hardware":"ESP32"}'));
    final ops = _StagingOpsHttp(stagedSize: 16, stallPoll: true);
    app.wifiOpsClientFactory = WifiOtaOpsClient(client: ops);
    Timer(const Duration(milliseconds: 50), app.requestCancel);

    await expectLater(
      app.runUpdate(version: version),
      throwsA(isA<UpdateFlowException>()
          .having((e) => e.message, 'message', contains('was stopped'))),
    );
    expect(ops.abortCalls, 1);
  });

  test('WiFi ops refuses an image larger than the slot', () async {
    const version = 'v1.18.0-r4';
    final app = await _appWithFlow({
      'start ota': 'Started: http://192.168.4.1/update',
    });
    app.nodeInfo = nodeInfo(
      targetId: targetIdForEnvironment('xiao_s3_wio'),
      slotSize: 4,
      features: otaFeatDelta | otaFeatApply | otaFeatWifiOta,
    );
    await _selectImage(app, 'xiao_s3_wio', version);
    app.setOtaMethod(OtaMethod.wifi);
    app.wifiConnectorFactory = FakeWifiConnector();
    app.wifiClientFactory =
        WifiOtaClient(client: _FakeHttp('{"id":"Roof","hardware":"ESP32"}'));
    app.wifiOpsClientFactory = WifiOtaOpsClient(client: _FakeOpsHttp(''));

    expect(() => app.runUpdate(version: version),
        throwsA(isA<UpdateFlowException>()));
    try {
      await app.runUpdate(version: version);
    } catch (_) {}
  });
}
