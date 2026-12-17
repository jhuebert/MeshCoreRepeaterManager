import 'dart:typed_data';

import 'package:companion_client/companion_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_protocol/mesh_protocol.dart';
import 'package:meshcore_repeater_manager/services/radio_plan.dart';
import 'package:meshcore_repeater_manager/services/resume_controller.dart';
import 'package:meshcore_repeater_manager/services/resume_store.dart';
import 'package:ota_core/ota_core.dart';

import 'support.dart';

class _Probe {
  _Probe() : runningSha = Uint8List(32);

  String? connectionProblem;
  Contact? target = contact('XiaoS3');
  ({bool ok, bool admin}) login = (ok: true, admin: true);
  String? selectionProblem;
  OtaNodeInfo? info;
  OtaStatus? status = nodeStatus(
      state: OtaPhase.staging, size: 1000, offset: 600, shaPrefix: '00');
  int? next = 7;
  OtaNodeStatus? live;
  String? stagedProblem;
  bool stagedChecked = false;
  final Uint8List runningSha;

  /// Channel-probe scripting: the companion starts on [companionNow], and
  /// a sign-in times out while it is tuned to a frequency in
  /// [loginTimeoutFreqs] (the repeater is on another channel).
  LoRaPreset? companionNow;
  final Set<int> loginTimeoutFreqs = <int>{};
  final List<LoRaPreset> tuned = <LoRaPreset>[];

  ResumePlan plan(
          {String? runningShaHex,
          int frames = 10,
          int sessionId = 0,
          bool onlineFetch = false,
          int imageSize = 1000,
          int radioMode = 0,
          LoRaPreset? radioPreset,
          LoRaPreset? livePreset,
          int? tempArmedAt}) =>
      ResumePlan(
        createdAt: 1,
        targetPublicKeyHex: contact('XiaoS3').publicKeyHex,
        targetName: 'XiaoS3',
        imageSha256: 'aa',
        imageSize: imageSize,
        version: 'v1.18.0-r4',
        targetId: targetIdForEnvironment('Xiao_S3_WIO_repeater_observer'),
        runningSha256: runningShaHex ?? bytesToHex(runningSha),
        frames: List<Uint8List>.filled(frames, Uint8List(2)),
        radioMode: radioMode,
        radioPreset: radioPreset,
        radioDurationMinutes: 10,
        enabledRadio2ForUpdate: false,
        manualRoutePath: '',
        transportKind: 'tcp',
        tcpHost: '127.0.0.1',
        tcpPort: 5000,
        bleDeviceId: null,
        sessionId: sessionId,
        onlineFetch: onlineFetch,
        livePreset: livePreset,
        tempArmedAt: tempArmedAt,
      );

  ResumeController controller(ResumePlan plan) {
    return ResumeController(
      plan: plan,
      connect: () async => connectionProblem,
      findContact: (_) => target,
      login: (_, __) async {
        final freq = companionNow?.frequencyHz;
        if (freq != null && loginTimeoutFreqs.contains(freq)) {
          throw CompanionTimeoutException('repeater login timed out');
        }
        return login;
      },
      tuneToPreset: (preset) async {
        tuned.add(preset);
        companionNow = preset;
      },
      companionPresetNow: () async => companionNow,
      restoreSelection: (_) async => selectionProblem,
      nodeInfo: (_) async => info,
      status: (_) async => status,
      nextExpected: (_) async => next,
      nodeStatus: (_) async => live,
      verifyStaged: (_, __) async {
        stagedChecked = true;
        return stagedProblem;
      },
    );
  }
}

const _livePreset = LoRaPreset(
  frequencyHz: 869618000,
  bandwidthHz: 62500,
  spreadingFactor: 8,
  codingRate: 5,
);

const _tempPreset = LoRaPreset(
  frequencyHz: 869431000,
  bandwidthHz: 125000,
  spreadingFactor: 7,
  codingRate: 5,
);

OtaNodeStatus liveStatus({
  int sessionId = 7,
  int nextExpected = 7,
  int written = 600,
  int features = otaFeatStagedHash,
}) =>
    OtaNodeStatus(
      wireVersion: otaWireVersion,
      targetId: targetIdForEnvironment('Xiao_S3_WIO_repeater_observer'),
      slotSize: 0x200000,
      maxLiteral: 173,
      features: features,
      runningVersion: 'v1.18.0',
      runningSha256: Uint8List(32),
      sessionId: sessionId,
      state: otaStateStaging,
      error: 0,
      imageSize: 1000,
      written: written,
      nextExpected: nextExpected,
      codecs: otaCodecDeflate,
      extensions: const [],
    );

void main() {
  late _Probe probe;
  late ResumePlan plan;

  setUp(() {
    probe = _Probe();
    plan = probe.plan();
    probe.info = nodeInfo(
      targetId: plan.targetId,
      runningSha256: probe.runningSha,
      runningVersion: 'v1.18.0',
    );
  });

  Future<ResumeDecision> check() => probe.controller(plan).check('password');

  test('a live staging session resumes from the node watermark', () async {
    final decision = await check();
    expect(decision.check, ResumeCheck.ready);
    expect(decision.nextExpected, 7);
    expect(decision.target?.name, 'XiaoS3');
    expect(decision.problem, isNull);
  });

  test('a verified staging only needs the apply', () async {
    probe.status = nodeStatus(
        state: OtaPhase.ready, size: 1000, offset: 1000, shaPrefix: '00');
    final decision = await check();
    expect(decision.check, ResumeCheck.readyToApply);
    expect(decision.nextExpected, 10);
  });

  test('a verified observer download only needs the apply', () async {
    plan = probe.plan(frames: 0, onlineFetch: true);
    probe.status = nodeStatus(
        state: OtaPhase.ready, size: 1000, offset: 1000, shaPrefix: '00');
    final decision = await check();
    expect(decision.check, ResumeCheck.readyToApply);
    expect(decision.nextExpected, 0);
  });

  test('a still-downloading observer image asks to check again', () async {
    plan = probe.plan(frames: 0, onlineFetch: true);
    probe.status = nodeStatus(
        state: OtaPhase.staging, size: 1000, offset: 600, shaPrefix: '00');
    probe.next = null; // no op watermark is consulted for a download
    final decision = await check();
    expect(decision.check, ResumeCheck.unavailable);
    expect(decision.problem, contains('still downloading'));
    expect(decision.nextExpected, isNull);
    expect(probe.stagedChecked, isFalse);
  });

  test('an observer plan with unknown size can still apply a ready node',
      () async {
    plan = probe.plan(frames: 0, onlineFetch: true, imageSize: 0);
    probe.status = nodeStatus(
        state: OtaPhase.ready, size: 1000, offset: 1000, shaPrefix: '00');
    final decision = await check();
    expect(decision.check, ResumeCheck.readyToApply);
  });

  test('a failed reconnect is reported and keeps the repeater identity',
      () async {
    probe.connectionProblem = 'TCP connect failed';
    final decision = await check();
    expect(decision.check, ResumeCheck.unavailable);
    expect(decision.problem, 'TCP connect failed');
    expect(decision.target?.name, 'XiaoS3');
  });

  test('a repeater missing from contacts cannot be resumed', () async {
    probe.target = null;
    final decision = await check();
    expect(decision.check, ResumeCheck.unavailable);
    expect(decision.problem, contains('contact list'));
  });

  test('a refused password asks for sign-in again', () async {
    probe.login = (ok: false, admin: false);
    final decision = await check();
    expect(decision.check, ResumeCheck.needsLogin);
    expect(decision.problem, contains('Sign-in was refused'));
  });

  test('a non-admin key asks for the admin password', () async {
    probe.login = (ok: true, admin: false);
    final decision = await check();
    expect(decision.check, ResumeCheck.needsLogin);
    expect(decision.problem, contains('not an admin'));
  });

  test('a missing saved image blocks resume', () async {
    probe.selectionProblem = 'image missing';
    final decision = await check();
    expect(decision.check, ResumeCheck.unavailable);
    expect(decision.problem, 'image missing');
  });

  test('no OP_INFO answer blocks resume', () async {
    probe.info = null;
    final decision = await check();
    expect(decision.check, ResumeCheck.unavailable);
    expect(decision.problem, contains('OTA handshake'));
  });

  test('a different board blocks resume', () async {
    probe.info = nodeInfo(
        targetId: 0xDEADBEEF,
        runningSha256: probe.runningSha,
        runningVersion: 'v1.18.0');
    final decision = await check();
    expect(decision.check, ResumeCheck.unavailable);
    expect(decision.problem, contains('not the repeater'));
  });

  test('a changed running image blocks resume', () async {
    probe.info = nodeInfo(
        targetId: plan.targetId,
        runningSha256: Uint8List.fromList(List.filled(32, 9)),
        runningVersion: 'v1.18.0');
    final decision = await check();
    expect(decision.check, ResumeCheck.unavailable);
    expect(decision.problem, contains('firmware changed'));
  });

  test('an empty saved hash skips the running-image check', () async {
    plan = probe.plan(runningShaHex: '');
    final decision = await check();
    expect(decision.check, ResumeCheck.ready);
  });

  test('no ota status answer blocks resume', () async {
    probe.status = null;
    final decision = await check();
    expect(decision.check, ResumeCheck.unavailable);
    expect(decision.problem, contains('did not answer'));
  });

  test('a different staged size blocks resume', () async {
    probe.status = nodeStatus(
        state: OtaPhase.staging, size: 999, offset: 600, shaPrefix: '00');
    final decision = await check();
    expect(decision.check, ResumeCheck.unavailable);
    expect(decision.problem, contains('different image'));
  });

  test('a staged offset past the image blocks resume', () async {
    probe.status = nodeStatus(
        state: OtaPhase.staging, size: 1000, offset: 1001, shaPrefix: '00');
    final decision = await check();
    expect(decision.check, ResumeCheck.unavailable);
    expect(decision.problem, contains('different image'));
  });

  test('an idle node has lost the staged upload', () async {
    probe.status = nodeStatus(
        state: OtaPhase.idle, size: 1000, offset: 0, shaPrefix: '00');
    final decision = await check();
    expect(decision.check, ResumeCheck.unavailable);
    expect(decision.problem, contains('no longer holds'));
  });

  test('an errored node has lost the staged upload', () async {
    probe.status = nodeStatus(
        state: OtaPhase.error,
        size: 1000,
        offset: 600,
        shaPrefix: '00',
        err: 5);
    final decision = await check();
    expect(decision.check, ResumeCheck.unavailable);
    expect(decision.problem, contains('no longer holds'));
  });

  test('a missing or unusable watermark blocks resume', () async {
    probe.next = null;
    expect((await check()).check, ResumeCheck.unavailable);
    probe.next = 1;
    expect((await check()).check, ResumeCheck.unavailable);
    plan = probe.plan(frames: 3);
    probe.next = 9;
    final decision = await check();
    expect(decision.check, ResumeCheck.unavailable);
    expect(decision.problem, contains('upload position'));
  });

  test('structured status supplies the watermark without a separate ask',
      () async {
    probe.live = liveStatus();
    probe.next = null; // the legacy OP_ASK is not consulted at all
    final decision = await check();
    expect(decision.check, ResumeCheck.ready);
    expect(decision.nextExpected, 7);
    expect(probe.stagedChecked, isTrue);
  });

  test('a matching session id confirms the staged bytes survived', () async {
    plan = probe.plan(sessionId: 7);
    probe.live = liveStatus(sessionId: 7);
    expect((await check()).check, ResumeCheck.ready);
  });

  test('a changed session id blocks resume after a repeater reboot', () async {
    plan = probe.plan(sessionId: 7);
    probe.live = liveStatus(sessionId: 9);
    final decision = await check();
    expect(decision.check, ResumeCheck.unavailable);
    expect(decision.problem, contains('repeater restarted'));
  });

  test('a staged-prefix mismatch stops before more ops are sent', () async {
    probe.live = liveStatus();
    probe.stagedProblem = 'staged bytes differ from the saved firmware';
    final decision = await check();
    expect(decision.check, ResumeCheck.unavailable);
    expect(decision.problem, probe.stagedProblem);
  });

  test('a node without staged hash skips the read-back check', () async {
    probe.live = liveStatus(features: 0);
    expect((await check()).check, ResumeCheck.ready);
    expect(probe.stagedChecked, isFalse);
  });

  test('structured status absent falls back to the legacy watermark', () async {
    probe.live = null;
    final decision = await check();
    expect(decision.check, ResumeCheck.ready);
    expect(decision.nextExpected, 7);
    expect(probe.stagedChecked, isFalse);
  });

  test('a sign-in timeout probes the saved temporary channel', () async {
    // The paused transfer restored the companion to live, but the
    // repeater is still on its temporary channel: the first sign-in
    // times out, the companion is tuned to the saved preset, and the
    // repeater answers there.
    plan = probe.plan(
      radioMode: RadioMode.tempRadio.index,
      radioPreset: _tempPreset,
      livePreset: _livePreset,
    );
    probe.companionNow = _livePreset;
    probe.loginTimeoutFreqs.add(_livePreset.frequencyHz);

    final decision = await check();

    expect(decision.check, ResumeCheck.ready);
    expect(probe.tuned.single.frequencyHz, _tempPreset.frequencyHz);
    expect(probe.companionNow?.frequencyHz, _tempPreset.frequencyHz);
  });

  test('a sign-in timeout probes back to the live channel', () async {
    // The companion was left on the temporary preset (its restore never
    // ran) and the repeater's window has since reverted to live.
    plan = probe.plan(
      radioMode: RadioMode.tempRadio.index,
      radioPreset: _tempPreset,
      livePreset: _livePreset,
    );
    probe.companionNow = _tempPreset;
    probe.loginTimeoutFreqs.add(_tempPreset.frequencyHz);

    final decision = await check();

    expect(decision.check, ResumeCheck.ready);
    expect(probe.tuned.single.frequencyHz, _livePreset.frequencyHz);
  });

  test('no answer on either channel names the temporary wait', () async {
    final armedAt = DateTime.now()
        .subtract(const Duration(minutes: 5))
        .millisecondsSinceEpoch;
    plan = probe.plan(
      radioMode: RadioMode.tempRadio.index,
      radioPreset: _tempPreset,
      livePreset: _livePreset,
      tempArmedAt: armedAt,
    );
    probe.companionNow = _livePreset;
    probe.loginTimeoutFreqs
      ..add(_livePreset.frequencyHz)
      ..add(_tempPreset.frequencyHz);

    final decision = await check();

    expect(decision.check, ResumeCheck.unavailable);
    expect(decision.problem, contains('temporary channel'));
    expect(decision.problem,
        contains(RadioPlan.clockOf(RadioPlan.tempRevertsAt(armedAt))));
    // Both channels were tried and the companion is back on live.
    expect(probe.tuned.map((p) => p.frequencyHz),
        [_tempPreset.frequencyHz, _livePreset.frequencyHz]);
    expect(probe.companionNow?.frequencyHz, _livePreset.frequencyHz);
  });

  test('no answer and no saved arm time still names the wait', () async {
    plan = probe.plan(
      radioMode: RadioMode.tempRadio.index,
      radioPreset: _tempPreset,
      livePreset: _livePreset,
    );
    probe.companionNow = _livePreset;
    probe.loginTimeoutFreqs
      ..add(_livePreset.frequencyHz)
      ..add(_tempPreset.frequencyHz);

    final decision = await check();

    expect(decision.problem, contains('within 15 minutes'));
  });

  test('a refused sign-in is an answer and never retunes', () async {
    plan = probe.plan(
      radioMode: RadioMode.tempRadio.index,
      radioPreset: _tempPreset,
      livePreset: _livePreset,
    );
    probe.companionNow = _livePreset;
    probe.login = (ok: false, admin: false);

    final decision = await check();

    expect(decision.check, ResumeCheck.needsLogin);
    expect(probe.tuned, isEmpty);
  });

  test('with no saved live preset the companion returns to its start',
      () async {
    // Old record: no live preset was saved. Probing the temporary
    // channel fails, and the companion is put back where it started.
    plan = probe.plan(
      radioMode: RadioMode.tempRadio.index,
      radioPreset: _tempPreset,
    );
    probe.companionNow = _livePreset;
    probe.loginTimeoutFreqs
      ..add(_livePreset.frequencyHz)
      ..add(_tempPreset.frequencyHz);

    final decision = await check();

    expect(decision.check, ResumeCheck.unavailable);
    expect(probe.tuned.map((p) => p.frequencyHz),
        [_tempPreset.frequencyHz, _livePreset.frequencyHz]);
    expect(probe.companionNow?.frequencyHz, _livePreset.frequencyHz);
  });

  test('no answer on a radio2 plan names the radio2 channel', () async {
    plan = probe.plan(
      radioMode: RadioMode.radio2.index,
      radioPreset: _tempPreset,
      livePreset: _livePreset,
    );
    probe.companionNow = _livePreset;
    probe.loginTimeoutFreqs
      ..add(_livePreset.frequencyHz)
      ..add(_tempPreset.frequencyHz);

    final decision = await check();

    expect(decision.check, ResumeCheck.unavailable);
    expect(decision.problem, contains('radio2 channel'));
  });

  test('a live-mesh plan has no saved channel to probe', () async {
    probe.companionNow = _livePreset;
    probe.loginTimeoutFreqs.add(_livePreset.frequencyHz);

    await expectLater(check(), throwsA(isA<CompanionTimeoutException>()));
    expect(probe.tuned, isEmpty);
  });
}
