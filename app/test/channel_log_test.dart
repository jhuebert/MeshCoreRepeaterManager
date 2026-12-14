import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_protocol/mesh_protocol.dart';
import 'package:ota_core/ota_core.dart';

import 'package:meshcore_repeater_manager/app_state.dart';

import 'support.dart';

const _slowRadio = RadioParams(
  frequencyHz: 926000000,
  bandwidthHz: 62500,
  spreadingFactor: 8,
  codingRate: 5,
);

const _fastRadio = RadioParams(
  frequencyHz: 926000000,
  bandwidthHz: 500000,
  spreadingFactor: 7,
  codingRate: 5,
);

void main() {
  test('slow 1-hop timing with duty and a known node', () {
    final app = AppState()..nodeInfo = nodeInfo();
    final timing = RouteTimingPolicy(
      radioParams: _slowRadio,
      hops: 1,
      dutyCycle: 0.5,
    );
    final line = app.channelLogLine(timing);

    expect(line, startsWith('channel: '));
    expect(line, contains('SF8'));
    expect(line, contains('1 hop(s)'));
    expect(
        line,
        contains(
            'spacing ${timing.opSpacing(payloadBytes: otaMaxPayload).inMilliseconds} ms'));
    expect(line, contains('window 14'));
    expect(line, contains('pacing duty 50%'));
    expect(line, contains('running v1.1.0-rc5'));
  });

  test('a known node airtime factor names the node duty', () {
    final app = AppState()..nodeAirtimeFactor = 9;
    final line = app.channelLogLine(
      const RouteTimingPolicy(
        radioParams: _slowRadio,
        hops: 1,
        dutyCycle: 0.1,
      ),
    );

    expect(line, contains('pacing duty 10% (node duty 10%)'));
  });

  test('flooded route without duty or node info omits both', () {
    final app = AppState();
    final line = app.channelLogLine(
      const RouteTimingPolicy(radioParams: _fastRadio, flooded: true),
    );

    expect(line, contains('flooded'));
    expect(line, isNot(contains('duty')));
    expect(line, isNot(contains('running')));
  });

  test('zero-hop fast timing reads as direct', () {
    final app = AppState();
    final line = app.channelLogLine(
      const RouteTimingPolicy(radioParams: _fastRadio, hops: 0),
    );

    expect(line, contains('direct'));
  });

  test('no timing, no line', () {
    expect(AppState().channelLogLine(null), isNull);
  });
}
