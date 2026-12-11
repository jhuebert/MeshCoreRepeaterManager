import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:meshcore_repeater_manager/app_state.dart';
import 'package:ota_core/ota_core.dart';

import 'support.dart';

void main() {
  test('a node that advertises selective acks gets them', () {
    final (on, why) = selectiveAckFor(nodeInfo(
        features:
            otaFeatDelta | otaFeatApply | otaFeatBlockHash | otaFeatSack));
    expect(on, isTrue);
    expect(why, 'selective acks: on');
  });

  test('a node without the feature is named as such', () {
    final (on, why) = selectiveAckFor(nodeInfo());
    expect(on, isFalse);
    expect(why, contains('does not support them'));
  });

  // Over a lossy relay the handshake is often lost. That is not old firmware,
  // and the log must not say it is.
  test('a lost handshake is not reported as a missing feature', () {
    final (on, why) = selectiveAckFor(null);
    expect(on, isFalse);
    expect(why, contains('did not answer'));
  });

  OtaNodeStatus capsWithFeatures(int features) => OtaNodeStatus(
        wireVersion: otaWireVersion,
        targetId: 0,
        slotSize: 0,
        maxLiteral: 173,
        features: features,
        runningVersion: '',
        runningSha256: Uint8List(32),
        sessionId: 0,
        state: otaStateIdle,
        error: 0,
        imageSize: 0,
        written: 0,
        nextExpected: 1,
        codecs: 0,
        extensions: const [],
      );

  // The in-run status is fresher than the sign-in probe: a node reflashed
  // since the probe must not be sent ops its current firmware refused.
  test('fresh status features win over the probe', () {
    final probe = nodeInfo(features: otaFeatDelta | otaFeatSack);
    final caps = capsWithFeatures(otaFeatDelta | otaFeatApply);
    final gate = transferGateFeatures(caps, probe);
    expect(gate, otaFeatDelta | otaFeatApply);
    final (on, _) = selectiveAckForFeatures(gate);
    expect(on, isFalse);
  });

  test('profile-less status falls back to the probe features', () {
    final probe = nodeInfo(features: otaFeatDelta | otaFeatSack);
    expect(transferGateFeatures(capsWithFeatures(0), probe),
        otaFeatDelta | otaFeatSack);
    expect(transferGateFeatures(null, probe), otaFeatDelta | otaFeatSack);
    expect(transferGateFeatures(null, null), isNull);
  });
}
