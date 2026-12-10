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
}
