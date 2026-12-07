import 'dart:typed_data';

import 'package:companion_client/companion_client.dart';
import 'package:device_link/device_link.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_protocol/mesh_protocol.dart';
import 'package:meshcore_repeater_manager/app_state.dart';
import 'package:meshcore_repeater_manager/services/board_family.dart';
import 'package:meshcore_repeater_manager/services/dfu_connector.dart';
import 'package:meshcore_repeater_manager/services/update_flow.dart';
import 'package:ota_core/ota_core.dart';

import 'support.dart';

const _imageText = 'a firmware image';
const _version = 'v1.19.0';

class _ScriptedClient extends CompanionClient {
  _ScriptedClient(super.link, this.replies);

  final Map<String, String> replies;

  @override
  Future<LoginResult> login(Contact target, String password,
      {Duration timeout = const Duration(seconds: 45)}) async {
    return const LoginResult(ok: true, isAdmin: true);
  }

  @override
  Future<String> remoteCli(Contact target, String command,
      {Duration timeout = const Duration(seconds: 45)}) async {
    for (final entry in replies.entries) {
      if (command.startsWith(entry.key)) return entry.value;
    }
    return 'OK';
  }
}

Future<AppState> _appWithFlow(Map<String, String> replies) async {
  final app = AppState();
  app.tcpLinkFactory = (_, __) {
    final link = FakeDeviceLink();
    link.frameHandler = (frame) {
      if (frame.isNotEmpty && frame[0] == cmdGetContacts) {
        link.simulatePush(
            Uint8List.fromList([respCodeEndOfContacts, 0, 0, 0, 0]));
      }
    };
    return link;
  };
  app.clientFactory = (link) => _ScriptedClient(link, replies);
  await app.connectTcp(host: '127.0.0.1', port: 5000);
  app.selectTarget(contact('Roof'));
  return app;
}

Future<void> _selectImage(AppState app, String env, String version) async {
  final lib = FakeLibrary();
  app.library = lib;
  final bytes = Uint8List.fromList(_imageText.codeUnits);
  final entry = lib.addImage(bytes, env: env, version: version);
  app.libraryEntries = await lib.list();
  await app.selectLibraryEntryForUpdate(entry);
}

String _sha16(Uint8List bytes) =>
    bytesToHex(AppState.sha256List(bytes).sublist(0, 8));

BluetoothDevice _fakeDevice() => BluetoothDevice.fromId('00:11:22:33:44:55');

void main() {
  test('dfuSupported follows the board family, never a stored flag', () async {
    final app = await _appWithFlow({});
    app.catalog = catalog([
      release('v1.19.0', images: [
        asset('rak4631_repeater', 'v1.19.0'),
        asset('rak4631_repeater_ota', 'v1.19.0'),
        asset('heltec_v3', 'v1.19.0'),
      ]),
    ]);
    // The probe matched the board reply for the plain build.
    app.nrf52Environment = 'rak4631_repeater';
    app.nodeInfo = nodeInfo(
        targetId: targetIdForEnvironment('rak4631_repeater'), slotSize: 0);
    expect(app.dfuSupported, isTrue);
    expect(app.dfuSeeded, isFalse);
    expect(app.dfuRollbackAvailable, isFalse);
    app.nrf52Environment = null;
    app.nodeInfo = nodeInfo(targetId: targetIdForEnvironment('heltec_v3'));
    expect(app.dfuSupported, isFalse);
    app.nodeInfo =
        nodeInfo(targetId: targetIdForEnvironment('rak4631_repeater_ota'));
    expect(app.dfuSupported, isTrue);
    expect(app.dfuSeeded, isTrue);
    expect(app.dfuRollbackAvailable, isTrue);
  });

  test('a stock nRF52 repeater is DFU eligible and proves version only',
      () async {
    final prefix = _sha16(Uint8List.fromList(_imageText.codeUnits));
    final app = await _appWithFlow({
      'start ota': 'OK - mac: 11:22:33:44:55:66',
      'ota status':
          'running=$_version sha=$prefix state=unsupported size=0 off=0 err=0',
      'version': '$_version (Build: today)',
    });
    app.wifiOnlyMode = true;
    app.stockNrf52Environment = 'rak4631_repeater';
    await _selectImage(app, 'rak4631_repeater', _version);
    app.setOtaMethod(OtaMethod.dfu);
    app.dfuConnectorFactory = FakeDfuConnector(scanDevice: _fakeDevice());

    await app.runUpdate(version: _version);

    expect(app.updatePhase, UpdatePhase.done);
    expect(app.verifyMatched, isTrue);
    expect(app.verificationLevel, VerificationLevel.versionOnly);
    expect(app.dfuProgress, 1.0);
    expect(app.dfuRollbackAvailable, isFalse);
  });

  test('a seeded node DFUs the ota build and proves the image hash', () async {
    const env = 'rak4631_repeater_ota';
    final prefix = _sha16(Uint8List.fromList(_imageText.codeUnits));
    final app = await _appWithFlow({
      'start ota': 'OK - mac: 11:22:33:44:55:66',
      'ota status':
          'running=$_version sha=$prefix state=idle size=0 off=0 err=0',
      'version': '$_version (Build: today)',
    });
    app.catalog = catalog([
      release('v1.19.0', images: [asset(env, 'v1.19.0')]),
    ]);
    app.nodeInfo = nodeInfo(targetId: targetIdForEnvironment(env));
    await _selectImage(app, env, _version);
    app.setOtaMethod(OtaMethod.dfu);
    app.dfuConnectorFactory = FakeDfuConnector(scanDevice: _fakeDevice());

    await app.runUpdate(version: _version);

    expect(app.updatePhase, UpdatePhase.done);
    expect(app.verifyMatched, isTrue);
    expect(app.verificationLevel, VerificationLevel.hash);
    expect(app.dfuRollbackAvailable, isTrue);
  });

  test('a seeded node never silently downgrades to the plain build', () async {
    const env = 'rak4631_repeater_ota';
    final app = await _appWithFlow({
      'start ota': 'OK - mac: 11:22:33:44:55:66',
    });
    app.catalog = catalog([
      release('v1.19.0', images: [asset(env, 'v1.19.0')]),
    ]);
    app.nodeInfo = nodeInfo(targetId: targetIdForEnvironment(env));
    await _selectImage(app, 'rak4631_repeater', _version);
    app.setOtaMethod(OtaMethod.dfu);
    app.dfuConnectorFactory = FakeDfuConnector(scanDevice: _fakeDevice());

    expect(() => app.runUpdate(version: _version),
        throwsA(isA<UpdateFlowException>()));
    try {
      await app.runUpdate(version: _version);
    } catch (_) {}
    expect(app.dfuProblem, contains('seeded'));
  });

  test('a plain node refuses the ota build without the USB seed', () async {
    final app = await _appWithFlow({
      'start ota': 'OK - mac: 11:22:33:44:55:66',
    });
    app.catalog = catalog([
      release('v1.19.0', images: [asset('rak4631_repeater_ota', 'v1.19.0')]),
    ]);
    app.nrf52Environment = 'rak4631_repeater';
    app.nodeInfo = nodeInfo(
        targetId: targetIdForEnvironment('rak4631_repeater'), slotSize: 0);
    await _selectImage(app, 'rak4631_repeater_ota', _version);
    app.setOtaMethod(OtaMethod.dfu);
    app.dfuConnectorFactory = FakeDfuConnector(scanDevice: _fakeDevice());

    expect(() => app.runUpdate(version: _version),
        throwsA(isA<UpdateFlowException>()));
    try {
      await app.runUpdate(version: _version);
    } catch (_) {}
    expect(app.dfuProblem, contains('not seeded'));
  });

  test('an unsupported platform shows the manual fallback', () async {
    final app = await _appWithFlow({
      'start ota': 'OK - mac: 11:22:33:44:55:66',
    });
    app.wifiOnlyMode = true;
    app.stockNrf52Environment = 'rak4631_repeater';
    await _selectImage(app, 'rak4631_repeater', _version);
    app.setOtaMethod(OtaMethod.dfu);
    app.dfuConnectorFactory = FakeDfuConnector(supportedValue: false);

    expect(() => app.runUpdate(version: _version),
        throwsA(isA<UpdateFlowException>()));
    try {
      await app.runUpdate(version: _version);
    } catch (_) {}
    expect(app.dfuPreflight, isTrue);
    expect(app.dfuProblem, AppState.dfuManualFallback);
  });

  test('a missing CLI trigger asks for the DFU mode button', () async {
    final app = await _appWithFlow({
      'start ota': 'Error',
    });
    app.wifiOnlyMode = true;
    app.stockNrf52Environment = 'rak4631_repeater';
    await _selectImage(app, 'rak4631_repeater', _version);
    app.setOtaMethod(OtaMethod.dfu);
    final connector = FakeDfuConnector(
      enterResult: DfuEnterResult.needsButton,
      scanDevice: _fakeDevice(),
    );
    app.dfuConnectorFactory = connector;

    expect(() => app.runUpdate(version: _version),
        throwsA(isA<UpdateFlowException>()));
    try {
      await app.runUpdate(version: _version);
    } catch (_) {}
    expect(connector.cliCommands, contains('start ota'));
    expect(app.dfuNeedsButton, isTrue);
    expect(connector.transferCalled, isFalse);
  });

  test('changing methods clears the DFU run', () async {
    final app = await _appWithFlow({});
    app.setOtaMethod(OtaMethod.dfu);
    app.dfuProgress = 0.5;
    app.dfuProblem = 'stale';
    app.setOtaMethod(OtaMethod.lora);
    expect(app.dfuProgress, 0.0);
    expect(app.dfuProblem, isNull);
  });

  test('esp32 board detection never makes DFU eligible', () {
    expect(isNrf52Environment('heltec_v3'), isFalse);
    expect(esp32EnvironmentForBoard('heltec V3', ['heltec_v3']), isNotNull);
  });
}
