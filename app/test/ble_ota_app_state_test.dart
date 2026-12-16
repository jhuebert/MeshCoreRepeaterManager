import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:ble_ota_core/ble_ota_core.dart';
import 'package:companion_client/companion_client.dart';
import 'package:device_link/device_link.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_protocol/mesh_protocol.dart';
import 'package:meshcore_repeater_manager/app_state.dart';
import 'package:meshcore_repeater_manager/services/ble_ota_connector.dart';
import 'package:meshcore_repeater_manager/services/radio_plan.dart';
import 'package:meshcore_repeater_manager/services/update_flow.dart';
import 'package:ota_core/ota_core.dart';

import 'support.dart';

const _stageLine = 'OK - staging armed (size=16) token=deadbeef';

String _statusLine({
  String state = 'idle',
  int size = 0,
  int off = 0,
  int err = 0,
}) =>
    'running=v1 sha=0000000000000000 state=$state '
    'size=$size off=$off err=$err';

class _ScriptedClient extends CompanionClient {
  _ScriptedClient(super.link, this.replies);

  final Map<String, String> replies;
  final List<String> commands = [];

  @override
  Future<LoginResult> login(Contact target, String password,
          {Duration timeout = const Duration(seconds: 45)}) async =>
      const LoginResult(ok: true, isAdmin: true);

  @override
  Future<String> remoteCli(Contact target, String command,
      {Duration timeout = const Duration(seconds: 45)}) async {
    commands.add(command);
    for (final entry in replies.entries) {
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

class _FakeBleSession implements BleOtaSession {
  _FakeBleSession({
    this.initialStatus,
    this.stageReply = _stageLine,
    this.opsReply = const OtaOpsReply(
      nextExpected: 999,
      status:
          'running=v1 sha=0000000000000000 state=staging size=16 off=16 err=0',
    ),
    this.failFirstOps = false,
    this.alwaysFailOps = false,
    this.failFirstPoll = false,
    this.stallPoll = false,
    this.stageError,
  });

  final String? initialStatus;
  final String stageReply;
  final OtaOpsReply opsReply;
  final bool failFirstOps;
  final bool alwaysFailOps;
  final bool failFirstPoll;
  final bool stallPoll;
  final Object? stageError;

  final List<String> cliCalls = [];
  final List<List<Uint8List>> batches = [];
  int statusCalls = 0;
  int stageCalls = 0;
  int opsCalls = 0;
  int pollCalls = 0;
  int abortCalls = 0;
  bool closed = false;

  @override
  Future<String> cli(String subcommand) async {
    cliCalls.add(subcommand);
    if (subcommand == 'status') return status();
    if (subcommand == 'abort') return abort();
    if (subcommand.startsWith('stage ')) return stageReply;
    return 'OK';
  }

  @override
  Future<String> status() async {
    statusCalls++;
    if (stageCalls == 0) {
      return initialStatus ?? _statusLine();
    }
    pollCalls++;
    if (failFirstPoll && pollCalls == 1) {
      throw const BleOtaOpsException('status lost');
    }
    if (stallPoll) return _statusLine(state: 'staging', size: 16, off: 16);
    return _statusLine(state: 'ready', size: 16, off: 16);
  }

  @override
  Future<String> stage({
    required int size,
    required String shaHex,
    required String version,
  }) async {
    stageCalls++;
    if (stageError != null) throw stageError!;
    return stageReply;
  }

  @override
  Future<OtaOpsReply> postOps(List<Uint8List> frames) async {
    opsCalls++;
    batches.add(frames);
    if (alwaysFailOps || (failFirstOps && opsCalls == 1)) {
      throw const BleOtaOpsException('window lost');
    }
    return opsReply;
  }

  @override
  Future<String> abort() async {
    abortCalls++;
    return 'OK - aborted';
  }

  @override
  Future<void> close() async {
    closed = true;
  }
}

class _FakeBleConnector implements BleOtaConnector {
  _FakeBleConnector(this.session,
      {this.supportedValue = true, this.connectError});

  final _FakeBleSession session;
  bool supportedValue;
  Object? connectError;
  final List<String?> macs = [];
  int connectCalls = 0;

  @override
  Future<bool> get supported async => supportedValue;

  @override
  Future<BleOtaSession> connect({
    String? mac,
    Duration timeout = const Duration(seconds: 30),
  }) async {
    connectCalls++;
    macs.add(mac);
    if (connectError != null) throw connectError!;
    return session;
  }
}

Future<AppState> _appWithFlow(
  Map<String, String> replies, {
  List<FakeDeviceLink>? createdLinks,
}) async {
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
    createdLinks?.add(link);
    return link;
  };
  app.clientFactory = (link) => _ScriptedClient(link, replies);
  await app.connectTcp(host: '127.0.0.1', port: 5000);
  app.selectTarget(contact('Roof'));
  return app;
}

Future<void> _selectImage(AppState app, String env, String version) async {
  final dir = await Directory.systemTemp.createTemp('mcrm_ble_test_');
  app.applicationSupportDirectory = () async => dir;
  await app.initServices();
  final bytes = Uint8List.fromList('a firmware image'.codeUnits);
  final entry = await app.importLocalImage(bytes,
      fileName: '$env-$version.bin', env: env, version: version);
  await app.selectLibraryEntryForUpdate(entry);
}

const _env = 't114_repeater_ota';
const _version = 'v1.19.0-r4';
int get _bleFeatures =>
    otaFeatDelta | otaFeatApply | otaFeatBlockHash | otaFeatBleOta;

Future<AppState> _bleApp({
  _FakeBleSession? session,
  _FakeBleConnector? connector,
  Map<String, String> replies = const {
    'start ota': 'OK - mac: A1:B2:C3:D4:E5:F6',
  },
  int slotSize = 0x200000,
  List<FakeDeviceLink>? createdLinks,
}) async {
  final app = await _appWithFlow(replies, createdLinks: createdLinks);
  app.nodeInfo = nodeInfo(
    targetId: targetIdForEnvironment(_env),
    slotSize: slotSize,
    features: _bleFeatures,
  );
  await _selectImage(app, _env, _version);
  app.setOtaMethod(OtaMethod.ble);
  final activeSession = session ?? _FakeBleSession();
  app.bleOtaConnectorFactory = connector ?? _FakeBleConnector(activeSession);
  return app;
}

void main() {
  test('BLE OTA eligibility follows the feature bit and platform', () async {
    final app = await _appWithFlow({});
    app.nodeInfo = nodeInfo(features: _bleFeatures, slotSize: 0x200000);
    expect(app.bleOtaSupported, isTrue);
    app.nodeInfo = nodeInfo(features: otaFeatDelta | otaFeatApply);
    expect(app.bleOtaSupported, isFalse);
    app.nodeInfo = nodeInfo(features: _bleFeatures, slotSize: 0);
    expect(app.bleOtaSupported, isFalse);
    app.nodeInfo = nodeInfo(features: _bleFeatures, slotSize: 0x200000);
    app.wifiOnlyMode = true;
    expect(app.bleOtaSupported, isFalse);
    app.wifiOnlyMode = false;
    app.bleOtaPlatformSupported = false;
    expect(app.bleOtaSupported, isFalse);
  });

  test('BLE update dispatches before the LoRa radio plan is checked', () async {
    final session = _FakeBleSession();
    final connector = _FakeBleConnector(session);
    final app = await _bleApp(session: session, connector: connector);
    app.radioPlan = const RadioPlan(
      mode: RadioMode.radio2,
      preset: LoRaPreset(
          frequencyHz: 0, bandwidthHz: 0, spreadingFactor: 0, codingRate: 0),
    );
    expect(app.radioPlanProblem, isNotNull);

    await app.runUpdate(version: _version);
    expect(app.updatePhase, UpdatePhase.readyToApply);
    expect(app.remoteDiff, isNull);
    expect(app.bleOtaProgress, 1);
    expect(app.bleOtaProblem, isNull);
    expect(connector.macs, ['A1:B2:C3:D4:E5:F6']);
    expect(session.stageCalls, 1);
    expect(session.opsCalls, greaterThanOrEqualTo(1));
    expect(session.closed, isTrue);
    expect((app.client as _ScriptedClient).commands, contains('start ota'));
  });

  test('start ota refusal fails before connecting', () async {
    final session = _FakeBleSession();
    final connector = _FakeBleConnector(session);
    final app = await _bleApp(
      session: session,
      connector: connector,
      replies: const {'start ota': 'Err - unsupported'},
    );
    await expectLater(
      app.runUpdate(version: _version),
      throwsA(isA<UpdateFlowException>()
          .having((e) => e.message, 'message', contains('could not start'))
          .having((e) => e.deviceReply, 'reply', 'Err - unsupported')),
    );
    expect(connector.connectCalls, 0);
    expect(app.updatePhase, UpdatePhase.failed);
    expect(app.bleOtaProblem, contains('could not start'));
  });

  test('lost start ota reply reports an unknown outcome', () async {
    final app = await _bleApp(replies: const {'start ota': '__timeout__'});
    await expectLater(
      app.runUpdate(version: _version),
      throwsA(isA<UpdateFlowException>()
          .having((e) => e.message, 'message', contains('No answer'))),
    );
    expect(app.updatePhase, UpdatePhase.failed);
  });

  test('a non-OK start reply is refused', () async {
    final app = await _bleApp(replies: const {'start ota': 'Started: nope'});
    await expectLater(
      app.runUpdate(version: _version),
      throwsA(isA<UpdateFlowException>()
          .having((e) => e.message, 'message', contains('did not start'))),
    );
    expect(app.updatePhase, UpdatePhase.failed);
    expect(app.bleOtaProblem, contains('did not start'));
  });

  test('connection failures report the friendly BLE error', () async {
    final session = _FakeBleSession();
    final connector = _FakeBleConnector(
      session,
      connectError:
          const BleOtaConnectionException('No repeater was found nearby.'),
    );
    final app = await _bleApp(session: session, connector: connector);
    await expectLater(
      app.runUpdate(version: _version),
      throwsA(isA<UpdateFlowException>().having(
          (e) => e.message, 'message', contains('No repeater was found'))),
    );
    expect(app.updatePhase, UpdatePhase.failed);
    expect(app.bleOtaProblem, contains('No repeater was found'));
    expect(session.closed, isFalse);
  });

  test('an unsupported connector is refused after start ota', () async {
    final connector =
        _FakeBleConnector(_FakeBleSession(), supportedValue: false);
    final app = await _bleApp(connector: connector);
    await expectLater(
      app.runUpdate(version: _version),
      throwsA(isA<UpdateFlowException>()
          .having((e) => e.message, 'message', contains('not available'))),
    );
    expect(connector.connectCalls, 0);
    expect(app.updatePhase, UpdatePhase.failed);
  });

  test('a stage error surfaces and closes the session', () async {
    final session = _FakeBleSession(
        stageError: const BleOtaOpsException('staging refused by node'));
    final app = await _bleApp(session: session);
    await expectLater(
      app.runUpdate(version: _version),
      throwsA(isA<UpdateFlowException>()
          .having((e) => e.message, 'message', contains('staging refused'))),
    );
    expect(session.closed, isTrue);
    expect(app.updatePhase, UpdatePhase.failed);
    expect(app.bleOtaProblem, contains('staging refused'));
  });

  test('a refused stage reply fails without sending ops', () async {
    final session = _FakeBleSession(stageReply: 'Err - refused');
    final app = await _bleApp(session: session);
    await expectLater(
      app.runUpdate(version: _version),
      throwsA(isA<UpdateFlowException>()
          .having((e) => e.deviceReply, 'device reply', 'Err - refused')),
    );
    expect(session.opsCalls, 0);
    expect(app.updatePhase, UpdatePhase.failed);
    expect(app.bleOtaProblem, contains('staging was refused'));
  });

  test('an unexpected connector error becomes a friendly failure', () async {
    final session = _FakeBleSession();
    final connector = _FakeBleConnector(session)
      ..connectError = StateError('gatt exploded');
    final app = await _bleApp(session: session, connector: connector);
    await expectLater(
      app.runUpdate(version: _version),
      throwsA(isA<UpdateFlowException>().having(
          (e) => e.message, 'message', contains('Bluetooth update failed'))),
    );
    expect(app.updatePhase, UpdatePhase.failed);
    expect(app.bleOtaProblem, contains('Bluetooth update failed'));
  });

  test('retry resumes a same-size staging without aborting', () async {
    final session = _FakeBleSession(
      initialStatus: _statusLine(state: 'staging', size: 16, off: 8),
    );
    final app = await _bleApp(session: session);
    await app.runUpdate(version: _version);
    expect(session.abortCalls, 0);
    expect(session.stageCalls, 1);
    expect(app.updatePhase, UpdatePhase.readyToApply);
  });

  test('retry aborts a staged image of another size', () async {
    final session = _FakeBleSession(
      initialStatus: _statusLine(state: 'staging', size: 999, off: 8),
    );
    final app = await _bleApp(session: session);
    await app.runUpdate(version: _version);
    expect(session.abortCalls, 1);
    expect(app.updatePhase, UpdatePhase.readyToApply);
  });

  test('a lost window reply is resent and the watermark repairs progress',
      () async {
    final session = _FakeBleSession(failFirstOps: true);
    final app = await _bleApp(session: session);
    await app.runUpdate(version: _version);
    expect(session.opsCalls, 2);
    expect(app.updatePhase, UpdatePhase.readyToApply);
    expect(app.log.join('\n'), contains('window at'));
  });

  test('a link that stays down keeps the staging and fails', () async {
    final session = _FakeBleSession(alwaysFailOps: true);
    final app = await _bleApp(session: session);
    await expectLater(
      app.runUpdate(version: _version),
      throwsA(isA<UpdateFlowException>()
          .having((e) => e.message, 'message', contains('retry to resume'))),
    );
    expect(session.opsCalls, 3);
    expect(session.abortCalls, 0);
    expect(app.updatePhase, UpdatePhase.failed);
    expect(app.bleOtaProblem, contains('window lost'));
  });

  test('a failed status poll during verification is retried', () async {
    final session = _FakeBleSession(failFirstPoll: true);
    final app = await _bleApp(session: session);
    await app.runUpdate(version: _version);
    expect(session.pollCalls, greaterThanOrEqualTo(2));
    expect(app.updatePhase, UpdatePhase.readyToApply);
  });

  test('stopping during the verification poll aborts and reports it', () async {
    final session = _FakeBleSession(stallPoll: true);
    final app = await _bleApp(session: session);
    Timer(const Duration(milliseconds: 50), app.requestCancel);
    await expectLater(
      app.runUpdate(version: _version),
      throwsA(isA<UpdateFlowException>()
          .having((e) => e.message, 'message', contains('was stopped'))),
    );
    expect(session.abortCalls, 1);
    expect(app.updatePhase, UpdatePhase.failed);
    expect(app.bleOtaProblem, 'The upload was stopped.');
  });

  test('staged verification errors fail the transfer', () async {
    final session = _FakeBleSession(
      opsReply: const OtaOpsReply(
        nextExpected: 999,
        status:
            'running=v1 sha=0000000000000000 state=error size=16 off=16 err=4',
      ),
    );
    final app = await _bleApp(session: session);
    await expectLater(
      app.runUpdate(version: _version),
      throwsA(isA<UpdateFlowException>()
          .having((e) => e.message, 'message', contains('did not pass'))),
    );
    expect(app.updatePhase, UpdatePhase.failed);
  });

  test('an image larger than the slot is refused', () async {
    final session = _FakeBleSession();
    final app = await _bleApp(session: session, slotSize: 4);
    await expectLater(
      app.runUpdate(version: _version),
      throwsA(isA<UpdateFlowException>()
          .having((e) => e.message, 'message', contains('larger than this'))),
    );
    expect(session.closed, isTrue);
    expect(app.updatePhase, UpdatePhase.failed);
  });

  test('a TCP companion stays connected during the BLE transfer', () async {
    final session = _FakeBleSession();
    final app = await _bleApp(session: session);
    final link = app.link;
    await app.runUpdate(version: _version);
    expect(identical(app.link, link), isTrue);
    expect(app.linkDown, isFalse);
    expect(app.updatePhase, UpdatePhase.readyToApply);
  });

  test('a BLE companion is released then reconnected after the transfer',
      () async {
    final session = _FakeBleSession();
    final created = <FakeDeviceLink>[];
    final app = await _bleApp(session: session, createdLinks: created);
    app.transportKind = 'ble';
    final first = app.link as FakeDeviceLink;

    await app.runUpdate(version: _version);
    expect(first.calls, contains('disconnect'));
    expect(created, hasLength(2));
    expect(identical(app.link, created.last), isTrue);
    expect(app.linkDown, isFalse);
    expect(app.updatePhase, UpdatePhase.readyToApply);
    expect(app.bleOtaProblem, isNull);
  });

  test('a failed companion reconnect keeps the verified staging ready',
      () async {
    final session = _FakeBleSession();
    final created = <FakeDeviceLink>[];
    final app = await _bleApp(session: session, createdLinks: created);
    app.transportKind = 'ble';
    app.tcpLinkFactory = (_, __) => throw StateError('companion away');

    await app.runUpdate(version: _version);
    expect(app.updatePhase, UpdatePhase.readyToApply);
    expect(app.linkDown, isTrue);
    expect(app.bleOtaProblem, contains('did not reconnect'));
    expect(session.closed, isTrue);
  });

  test('a BLE companion is restored after a BLE transfer failure', () async {
    final session = _FakeBleSession(
        stageError: const BleOtaOpsException('staging refused'));
    final connector = _FakeBleConnector(session);
    final created = <FakeDeviceLink>[];
    final app = await _bleApp(
      session: session,
      connector: connector,
      createdLinks: created,
    );
    app.transportKind = 'ble';
    await expectLater(
      app.runUpdate(version: _version),
      throwsA(isA<UpdateFlowException>()),
    );
    expect(created, hasLength(2));
    expect(app.linkDown, isFalse);
    expect(app.updatePhase, UpdatePhase.failed);
  });

  test('changing the method clears BLE progress and problem state', () async {
    final app = AppState();
    app.bleOtaProgress = 0.5;
    app.bleOtaProblem = 'failed';
    app.setOtaMethod(OtaMethod.ble);
    app.setOtaMethod(OtaMethod.lora);
    expect(app.bleOtaProgress, 0);
    expect(app.bleOtaProblem, isNull);
  });
}
