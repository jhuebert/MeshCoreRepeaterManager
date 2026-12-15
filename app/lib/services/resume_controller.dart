import 'package:companion_client/companion_client.dart';
import 'package:mesh_protocol/mesh_protocol.dart';
import 'package:ota_core/ota_core.dart';

import 'radio_plan.dart';
import 'resume_store.dart';

/// What a reconnect found when checking a saved update.
enum ResumeCheck {
  idle,
  checking,
  needsLogin,
  ready,
  readyToApply,
  unavailable,
}

class ResumeDecision {
  const ResumeDecision({
    required this.check,
    this.problem,
    this.target,
    this.nextExpected,
  });

  final ResumeCheck check;
  final String? problem;
  final Contact? target;
  final int? nextExpected;
}

/// Decides whether a saved update can continue, given the live node's answers.
///
/// Kept separate from [AppState] so every branch — including the refusals — is
/// directly testable without a radio. It performs no writes to the node: the
/// only op that changes the node (`OP_START`) was already sent before the
/// crash, and a resume only asks read-only questions. The one write it can
/// request is retuning the companion itself ([tuneToPreset]) while looking
/// for a repeater a paused transfer left on a private channel.
class ResumeController {
  ResumeController({
    required this.plan,
    required this.connect,
    required this.findContact,
    required this.login,
    required this.restoreSelection,
    required this.nodeInfo,
    required this.status,
    required this.nextExpected,
    this.nodeStatus,
    this.verifyStaged,
    this.tuneToPreset,
    this.companionPresetNow,
  });

  final ResumePlan plan;

  /// Null on success, or a message explaining why reconnecting failed.
  final Future<String?> Function() connect;

  final Contact? Function(String publicKeyHex) findContact;

  /// Whether the login succeeded and whether it carries admin rights.
  final Future<({bool ok, bool admin})> Function(
      Contact target, String password) login;

  /// Load the saved image and radio plan. Null on success, else the reason.
  final Future<String?> Function(ResumePlan plan) restoreSelection;

  final Future<OtaNodeInfo?> Function(Contact target) nodeInfo;
  final Future<OtaStatus?> Function(Contact target) status;
  final Future<int?> Function(Contact target) nextExpected;

  /// The structured status op, when the node implements it. One query yields
  /// the session id and the upload position, so no separate OP_ASK is needed.
  /// Null on a node that predates the op.
  final Future<OtaNodeStatus?> Function(Contact target)? nodeStatus;

  /// Hash the node's staged prefix against the saved image. Null means the
  /// bytes match (or the check is unavailable); otherwise a reason to stop.
  final Future<String?> Function(Contact target, int written)? verifyStaged;

  /// Tune the companion to [preset] while looking for the repeater. Only
  /// used when a sign-in on the companion's current preset timed out and
  /// the saved plan carries a private preset: a transfer paused by a
  /// dropped companion link can leave the repeater on its temporary
  /// channel while the companion is restored to the live one (or the
  /// other way round), and the saved presets say where to look.
  final Future<void> Function(LoRaPreset preset)? tuneToPreset;

  /// The preset the companion is tuned to right now, used to avoid
  /// retuning to the channel a timed-out sign-in just failed on. Null
  /// (or absent) means unknown: the saved channel is tried anyway.
  final Future<LoRaPreset?> Function()? companionPresetNow;

  Future<ResumeDecision> check(String password) async {
    final connectionProblem = await connect();
    if (connectionProblem != null) {
      return ResumeDecision(
          check: ResumeCheck.unavailable,
          problem: connectionProblem,
          target: findContact(plan.targetPublicKeyHex));
    }
    final target = findContact(plan.targetPublicKeyHex);
    if (target == null) {
      return ResumeDecision(
        check: ResumeCheck.unavailable,
        problem: 'The repeater is not in this companion’s contact list.',
      );
    }
    ({bool ok, bool admin}) result;
    try {
      result = await login(target, password);
    } on CompanionTimeoutException {
      // No answer on the companion's current preset. A paused off-mesh
      // transfer can leave the repeater and the companion on different
      // channels (the restore that failed mid-pause is the known case):
      // look on the plan's private channel, then back on the live one.
      // A definite refusal is an answer and never reaches here.
      final probed = await _loginOnSavedChannels(target, password);
      if (probed == null) {
        return ResumeDecision(
          check: ResumeCheck.unavailable,
          target: target,
          problem: _noAnswerProblem(),
        );
      }
      result = probed;
    }
    if (!result.ok) {
      return ResumeDecision(
        check: ResumeCheck.needsLogin,
        target: target,
        problem: 'Sign-in was refused. Check the admin password.',
      );
    }
    if (!result.admin) {
      return ResumeDecision(
        check: ResumeCheck.needsLogin,
        target: target,
        problem:
            'This key is not an admin on the repeater. Enter the admin password.',
      );
    }
    final selectionProblem = await restoreSelection(plan);
    if (selectionProblem != null) {
      return ResumeDecision(
          check: ResumeCheck.unavailable,
          target: target,
          problem: selectionProblem);
    }
    final info = await nodeInfo(target);
    if (info == null || info.targetId != plan.targetId) {
      return ResumeDecision(
        check: ResumeCheck.unavailable,
        target: target,
        problem: 'This is not the repeater the update was started on, or it is '
            'running firmware without the OTA handshake.',
      );
    }
    if (plan.runningSha256.isNotEmpty &&
        bytesToHex(info.runningSha256) != plan.runningSha256) {
      return ResumeDecision(
        check: ResumeCheck.unavailable,
        target: target,
        problem: 'The repeater’s firmware changed since this update was saved.',
      );
    }
    // The structured report is available on nodes with the new capability
    // API. Its session id turns "did the repeater reboot?" from a guess into a
    // fact, and it carries the upload position so no separate OP_ASK is sent.
    final live = nodeStatus == null ? null : await nodeStatus!(target);
    if (live != null &&
        plan.sessionId != 0 &&
        live.sessionId != plan.sessionId) {
      return ResumeDecision(
        check: ResumeCheck.unavailable,
        target: target,
        problem: 'The repeater restarted since the update was saved, so the '
            'uploaded part is gone. Start a new update.',
      );
    }

    final cliStatus = await status(target);
    if (cliStatus == null) {
      return ResumeDecision(
        check: ResumeCheck.unavailable,
        target: target,
        problem: 'The repeater did not answer `ota status`.',
      );
    }
    // An observer download plan may carry no known size (size 0); the
    // node's own size is then the only fact, and the SHA gate already
    // proved the staged image when it reached ready.
    final sizeKnown = !plan.onlineFetch || plan.imageSize > 0;
    if (sizeKnown &&
        (cliStatus.size != plan.imageSize ||
            cliStatus.offset > plan.imageSize)) {
      return ResumeDecision(
        check: ResumeCheck.unavailable,
        target: target,
        problem:
            'The repeater is staging a different image than the saved one.',
      );
    }
    if (cliStatus.state == OtaPhase.ready) {
      return ResumeDecision(
        check: ResumeCheck.readyToApply,
        target: target,
        nextExpected: plan.frames.length,
      );
    }
    if (cliStatus.state != OtaPhase.staging) {
      return ResumeDecision(
        check: ResumeCheck.unavailable,
        target: target,
        problem: 'The repeater no longer holds the staged update. The firmware '
            'is still saved here, but the upload must start over.',
      );
    }
    if (plan.onlineFetch) {
      // The node downloads this image itself; there is no op stream to
      // resume. Until it reports ready the only honest answer is to wait
      // and check again. The saved plan stays for that recheck.
      return ResumeDecision(
        check: ResumeCheck.unavailable,
        target: target,
        problem: 'The repeater is still downloading this update. '
            'Check again in a bit.',
      );
    }
    // Before sending more ops, prove the bytes already staged are the prefix
    // of the saved image. A node that kept its session but lost flash contents
    // is otherwise only caught by the SHA gate at OP_END — after the whole
    // remainder has been uploaded.
    if (live != null &&
        live.supports(otaFeatStagedHash) &&
        verifyStaged != null &&
        live.written > 0) {
      final problem = await verifyStaged!(target, live.written);
      if (problem != null) {
        return ResumeDecision(
          check: ResumeCheck.unavailable,
          target: target,
          problem: problem,
        );
      }
    }
    int? next = live?.nextExpected;
    next ??= await nextExpected(target);
    if (next == null || next < 2 || next - 1 > plan.frames.length) {
      return ResumeDecision(
        check: ResumeCheck.unavailable,
        target: target,
        problem: 'The repeater did not report a usable upload position.',
      );
    }
    return ResumeDecision(
      check: ResumeCheck.ready,
      target: target,
      nextExpected: next,
    );
  }

  /// Sign in again on each channel the saved plan knows about: the
  /// private preset the transfer ran on, then the live preset. Returns
  /// the first sign-in the repeater actually answered (success, refusal
  /// or non-admin all count: the node was found), or null when no channel
  /// answered. The companion is left on the channel that answered, so
  /// the read-only questions that follow run on that channel; when
  /// nothing answers it is put back on the live preset when one is known.
  ///
  /// Throws [CompanionTimeoutException] unchanged when there is no saved
  /// channel to try, preserving the caller's existing handling.
  Future<({bool ok, bool admin})?> _loginOnSavedChannels(
      Contact target, String password) async {
    final tune = tuneToPreset;
    final saved = _planMode == RadioMode.liveMesh ? null : plan.radioPreset;
    if (tune == null || saved == null) {
      throw CompanionTimeoutException('repeater login timed out');
    }
    LoRaPreset? current;
    try {
      current = await companionPresetNow?.call();
    } catch (_) {
      current = null;
    }

    Future<({bool ok, bool admin})?> tryOn(LoRaPreset preset) async {
      final now = current;
      if (now != null && preset.samePreset(now)) return null;
      try {
        await tune(preset);
      } catch (_) {
        return null;
      }
      current = preset;
      try {
        return await login(target, password);
      } catch (_) {
        return null;
      }
    }

    final beforeProbe = current;
    final onSaved = await tryOn(saved);
    if (onSaved != null) return onSaved;
    final live = plan.livePreset;
    if (live != null && !live.samePreset(saved)) {
      final onLive = await tryOn(live);
      if (onLive != null) return onLive;
    }
    // Nothing answered: leave the companion where the mesh can reach the
    // repeater again. The live preset wins; failing that, the channel it
    // was on before probing (when that was known and different).
    final back = live ?? beforeProbe;
    final present = current;
    if (back != null && present != null && !back.samePreset(present)) {
      try {
        await tune(back);
      } catch (_) {}
    }
    return null;
  }

  RadioMode get _planMode =>
      RadioMode.values[plan.radioMode.clamp(0, RadioMode.values.length - 1)];

  /// Why a resume check failed on every channel it tried, in operator
  /// terms. The temporary-channel case names the preset and when the
  /// repeater switches back by itself, so waiting it out is a choice the
  /// operator can make instead of a repeater that looks broken.
  String _noAnswerProblem() {
    final preset = plan.radioPreset;
    if (_planMode == RadioMode.tempRadio && preset != null) {
      final armed = plan.tempArmedAt;
      final back = armed == null
          ? 'within 15 minutes of its last temporary-channel arm'
          : RadioPlan.tempRevertsAt(armed).isAfter(DateTime.now())
              ? 'by ${RadioPlan.clockOf(RadioPlan.tempRevertsAt(armed))}'
              : 'already; it should be back on the live channel now';
      return 'The repeater did not answer on the live channel or the '
          'temporary channel (${preset.label}). If it is still on the '
          'temporary channel, it switches back $back. Check again then.';
    }
    if (_planMode == RadioMode.radio2 && preset != null) {
      return 'The repeater did not answer on the live channel or its '
          'radio2 channel (${preset.label}). Check again in a bit.';
    }
    return 'The repeater did not answer. Check again in a bit.';
  }
}
