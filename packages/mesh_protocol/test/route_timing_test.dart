import 'dart:typed_data';

import 'package:mesh_protocol/mesh_protocol.dart';
import 'package:test/test.dart';

RadioParams preset({required int sf, required int bw, required int cr}) =>
    RadioParams(
      frequencyHz: 869618000,
      bandwidthHz: bw,
      spreadingFactor: sf,
      codingRate: cr,
    );

Contact contactFor({int outPathLen = -1, List<int> path = const []}) => Contact(
      publicKey: Uint8List.fromList(List<int>.generate(32, (i) => i + 1)),
      name: 'tower-1',
      advType: advTypeRepeater,
      outPathLen: outPathLen,
      outPath: Uint8List.fromList(path),
    );

void main() {
  final ukNarrow = preset(sf: 8, bw: 62500, cr: 8);
  final usNarrow = preset(sf: 7, bw: 62500, cr: 5);
  final bench = preset(sf: 7, bw: 500000, cr: 5);

  test('firmware estimate mirrors the companion formula', () {
    // DIRECT 0/1/2 hops: 500 + (air * 6 + 250) * (hops + 1).
    for (var hops = 0; hops <= 2; hops++) {
      final policy = RouteTimingPolicy(radioParams: ukNarrow, hops: hops);
      final air = policy.airtimeFor(32).inMilliseconds;
      expect(
        policy.firmwareEstimateMs(payloadBytes: 32),
        500 + (air * 6 + 250) * (hops + 1),
      );
    }
    // Flood: 500 + 16 * airtime.
    final flood = RouteTimingPolicy(radioParams: ukNarrow, flooded: true);
    final air = flood.airtimeFor(32).inMilliseconds;
    expect(flood.firmwareEstimateMs(payloadBytes: 32), 500 + 16 * air);
    // Unknown hops flood.
    final unknown = RouteTimingPolicy(radioParams: ukNarrow);
    expect(unknown.flooded, isFalse);
    expect(unknown.firmwareEstimateMs(payloadBytes: 32), 500 + 16 * air);
  });

  test('UK narrow at 1 hop outlasts the legacy 2s probe window', () {
    final policy = RouteTimingPolicy(radioParams: ukNarrow, hops: 1);
    final timeout = policy.responseTimeout(
      requestBytes: 32,
      responseBytes: 84,
      floor: const Duration(seconds: 2),
    );
    expect(timeout, greaterThan(const Duration(seconds: 4)));
    expect(policy.firmwareEstimateMs(payloadBytes: 184), greaterThan(15000));
  });

  test('bench preset keeps the legacy floor', () {
    final policy = RouteTimingPolicy(radioParams: bench, hops: 0);
    final timeout = policy.responseTimeout(
      requestBytes: 32,
      responseBytes: 84,
      floor: const Duration(seconds: 2),
    );
    expect(timeout, const Duration(seconds: 2));
  });

  test('more hops mean longer timeouts and wider spacing', () {
    final zero = RouteTimingPolicy(radioParams: ukNarrow, hops: 0);
    final one = RouteTimingPolicy(radioParams: ukNarrow, hops: 1);
    final two = RouteTimingPolicy(radioParams: ukNarrow, hops: 2);
    final t0 = zero.responseTimeout(requestBytes: 32, responseBytes: 84);
    final t1 = one.responseTimeout(requestBytes: 32, responseBytes: 84);
    final t2 = two.responseTimeout(requestBytes: 32, responseBytes: 84);
    expect(t1, greaterThan(t0));
    expect(t2, greaterThan(t1));
    expect(
      one.opSpacing(payloadBytes: 184),
      greaterThan(zero.opSpacing(payloadBytes: 184)),
    );
    expect(
      two.opSpacing(payloadBytes: 184),
      greaterThan(one.opSpacing(payloadBytes: 184)),
    );
    // Window shrinks to fit a ~30s budget on slow links, 16 on fast links.
    expect(one.windowSizeFor(payloadBytes: 184), lessThan(16));
    expect(
      RouteTimingPolicy(radioParams: bench, hops: 0)
          .windowSizeFor(payloadBytes: 184),
      16,
    );
  });

  test('duty cycle floors spacing at the sustained budget rate', () {
    final plain = RouteTimingPolicy(radioParams: ukNarrow, hops: 0);
    final air = plain.airtimeFor(184);
    final half =
        RouteTimingPolicy(radioParams: ukNarrow, hops: 0, dutyCycle: 0.5);
    expect(
      half.opSpacing(payloadBytes: 184),
      Duration(microseconds: (air.inMicroseconds / 0.5).round()),
    );
    final tenth =
        RouteTimingPolicy(radioParams: ukNarrow, hops: 0, dutyCycle: 0.1);
    expect(
      tenth.opSpacing(payloadBytes: 184),
      Duration(microseconds: (air.inMicroseconds / 0.1).round()),
    );
    expect(tenth.opSpacing(payloadBytes: 184),
        greaterThan(half.opSpacing(payloadBytes: 184)));
    // At 10% the ~30s window budget fits only a few ops (clamped to 4).
    expect(tenth.windowSizeFor(payloadBytes: 184), 4);
    // Fast presets keep today's spacing: the duty floor (2 x ~74ms) sits
    // under the 150ms op-spacing floor.
    final fast = RouteTimingPolicy(radioParams: bench, hops: 0, dutyCycle: 0.5);
    expect(
        fast.opSpacing(payloadBytes: 184), const Duration(milliseconds: 150));
    // Helpers: factor ms -> duty; pacing duty caps at the 50% relay default.
    expect(dutyCycleForAirtimeFactorMs(0), 1.0);
    expect(dutyCycleForAirtimeFactorMs(1000), 0.5);
    expect(dutyCycleForAirtimeFactorMs(9000), closeTo(0.1, 1e-9));
    expect(
        pacingDutyCycle(
            const TuningParams(rxDelayBaseMs: 0, airtimeFactorMs: 0)),
        0.5);
    expect(
        pacingDutyCycle(
            const TuningParams(rxDelayBaseMs: 0, airtimeFactorMs: 9000)),
        closeTo(0.1, 1e-9));
  });

  test('per-size spacing prices COPY and ASK below a literal packet', () {
    final policy =
        RouteTimingPolicy(radioParams: ukNarrow, hops: 1, dutyCycle: 0.1);
    final ask = policy.spacingForRawBytes(23);
    final copy = policy.spacingForRawBytes(39);
    final lit = policy.spacingForRawBytes(167);
    expect(ask, lessThan(copy));
    expect(copy, lessThan(lit));
    // At 10% duty the floor is exactly airtime / duty for each size, so a
    // mixed stream averages exactly the sustained budget.
    expect(
      copy,
      Duration(
          microseconds: (policy.airtimeFor(39).inMicroseconds / 0.1).round()),
    );
    // Without a duty budget the pipeline term still scales with size.
    final legacy = RouteTimingPolicy(radioParams: ukNarrow, hops: 1);
    expect(legacy.spacingForRawBytes(39),
        lessThan(legacy.spacingForRawBytes(167)));
    // Path bytes: per-hop hash size times hops; floods carry none.
    expect(
      RouteTimingPolicy(radioParams: ukNarrow, hops: 2, pathHashSize: 3)
          .pathBytesTotal,
      6,
    );
    expect(
      RouteTimingPolicy(radioParams: ukNarrow, flooded: true, pathHashSize: 3)
          .pathBytesTotal,
      0,
    );
  });

  test('fromContact reads the hop count from the stored path', () {
    final oneHopContact = contactFor(
      outPathLen: PathUtils.encodePathLen(1, 1),
      path: const [0xC0],
    );
    final policy = RouteTimingPolicy.fromContact(
      contact: oneHopContact,
      radioParams: ukNarrow,
    );
    expect(policy.hops, 1);
    expect(policy.flooded, isFalse);

    final floodContact = contactFor(outPathLen: -1);
    final flooded = RouteTimingPolicy.fromContact(
      contact: floodContact,
      radioParams: ukNarrow,
    );
    expect(flooded.flooded, isTrue);

    final zeroHop = RouteTimingPolicy.fromContact(
      contact: oneHopContact,
      radioParams: ukNarrow,
      zeroHop: true,
    );
    expect(zeroHop.hops, 0);
  });

  test('effectiveTimeout honours the companion estimate', () {
    const configured = Duration(seconds: 2);
    expect(effectiveTimeout(configured, 0), configured);
    expect(effectiveTimeout(configured, 1000), configured);
    expect(
      effectiveTimeout(configured, 4000),
      const Duration(milliseconds: 5000),
    );
  });

  test('derived helpers follow the policy', () {
    final one = RouteTimingPolicy.forHops(radioParams: ukNarrow, hops: 1);
    expect(one.hops, 1);
    expect(one.cliTimeout(), greaterThan(const Duration(seconds: 5)));
    expect(one.askSettle, greaterThan(const Duration(seconds: 1)));
    expect(one.maxReasks, 2);
    final zero = RouteTimingPolicy(radioParams: bench, hops: 0);
    expect(zero.maxReasks, 1);
    expect(
      zero.responseTimeout(
        requestBytes: 32,
        responseBytes: 84,
        floor: const Duration(seconds: 2),
        cap: const Duration(seconds: 3),
      ),
      const Duration(seconds: 2),
    );
  });

  test('USA narrow is strictly faster than UK narrow at 1 hop', () {
    final uk = RouteTimingPolicy(radioParams: ukNarrow, hops: 1);
    final us = RouteTimingPolicy(radioParams: usNarrow, hops: 1);
    expect(
      uk.responseTimeout(requestBytes: 32, responseBytes: 84),
      greaterThan(us.responseTimeout(requestBytes: 32, responseBytes: 84)),
    );
    expect(uk.isSlow, isTrue);
    expect(RouteTimingPolicy(radioParams: bench, hops: 0).isSlow, isFalse);
  });
}
