import 'airtime.dart';
import 'models.dart';
import 'paths.dart';

/// Radio/hop-aware timing for OTA exchanges over LoRa.
///
/// The stock companion firmware already computes a per-request timeout
/// (`calcDirectTimeoutMillisFor` / `calcFloodTimeoutMillisFor` in
/// `BaseChatMesh.cpp`) from the request's airtime and the stored path's hop
/// count, and returns it as `estTimeoutMs` in `RESP_CODE_SENT`. The app must
/// not ignore that: on slow narrow presets (e.g. EU/UK SF8/BW62.5/CR8) a
/// single round-trip is several seconds, and each relay hop roughly doubles
/// it, so any fixed 2-10 s timeout silently fails at 1 hop.
///
/// This policy mirrors the firmware formula from the app side (preset +
/// hop count are known before the first exchange) and is used as a floor
/// for every OTA timeout; the companion's `estTimeoutMs` remains
/// authoritative when present (`[effectiveTimeout]`).
class RouteTimingPolicy {
  const RouteTimingPolicy({
    required this.radioParams,
    this.hops,
    this.flooded = false,
    this.safetyFactor = 1.25,
    this.opSpacingFloor = const Duration(milliseconds: 150),
    this.dutyCycle,
    this.pathHashSize = 1,
  });

  /// Radio the exchange runs on (companion preset, or node preset once
  /// known; off-mesh plans move both ends to the plan preset).
  final RadioParams radioParams;

  /// DIRECT hop count from the stored path (`path_len & 0x3F`), or null when
  /// no DIRECT path is known (the request floods).
  final int? hops;

  /// True when the request goes out as a flood (no DIRECT route).
  final bool flooded;

  /// Multiplier over the firmware estimate, covering response size and
  /// jitter. 1.0 is the firmware model; callers that pass a floor (the
  /// legacy constant) only ever wait longer on slow links.
  final double safetyFactor;

  /// Minimum spacing between queued ops, so fast presets keep today's
  /// behaviour.
  final Duration opSpacingFloor;

  /// Sustained TX duty-cycle budget (fraction, 0–1) the pacing must
  /// respect, or null when unknown (legacy spacing). The firmware budget
  /// (`Dispatcher`) defers TX once the bucket empties, so offering more
  /// than `airtime / dutyCycle` per packet builds a queue whose delayed
  /// replies read as timeouts and multiply retries. See [pacingDutyCycle].
  final double? dutyCycle;

  /// Bytes of direct-route path each packet carries (`PATH_HASH_SIZE`):
  /// 1 in most builds, 3 in others. Only shifts the raw packet size used
  /// for per-frame spacing; the padding boundary is path-independent.
  final int pathHashSize;

  /// Path bytes on one packet of this route (0 when flooded or zero-hop).
  int get pathBytesTotal => flooded ? 0 : pathHashSize * (hops ?? 0);

  double? get _effectiveDuty {
    final d = dutyCycle;
    if (d == null || d <= 0) return null;
    return d > 1 ? 1.0 : d;
  }

  /// Whether the route counts as slow: flooded, 2+ hops, or a preset whose
  /// max-packet airtime exceeds 800 ms.
  bool get isSlow =>
      flooded ||
      (hops ?? 0) >= 2 ||
      airtimeFor(184) > const Duration(milliseconds: 800);

  /// Build the policy for a companion-routed target.
  ///
  /// A [zeroHop] plan (tempradio / radio2) is zero-hop by definition and
  /// ignores the stored path. Otherwise a contact with no DIRECT route
  /// floods.
  factory RouteTimingPolicy.fromContact({
    required Contact contact,
    required RadioParams radioParams,
    bool zeroHop = false,
    double? dutyCycle,
  }) {
    if (zeroHop) {
      return RouteTimingPolicy(
          radioParams: radioParams, hops: 0, dutyCycle: dutyCycle);
    }
    if (!contact.hasDirectRoute) {
      return RouteTimingPolicy(
          radioParams: radioParams, flooded: true, dutyCycle: dutyCycle);
    }
    return RouteTimingPolicy(
      radioParams: radioParams,
      hops: PathUtils.getHashCount(contact.outPathLen),
      dutyCycle: dutyCycle,
      pathHashSize: PathUtils.getHashSize(contact.outPathLen),
    );
  }

  /// Explicit-hop factory for bench/manual paths.
  factory RouteTimingPolicy.forHops({
    required RadioParams radioParams,
    required int hops,
    double? dutyCycle,
    int pathHashSize = 1,
  }) =>
      RouteTimingPolicy(
          radioParams: radioParams,
          hops: hops,
          dutyCycle: dutyCycle,
          pathHashSize: pathHashSize);

  /// LoRa time-on-air for one frame of [payloadBytes] on this radio.
  Duration airtimeFor(int payloadBytes) => Duration(
        microseconds: loraTimeOnAirMicros(
          payloadBytes: payloadBytes,
          spreadingFactor: radioParams.spreadingFactor,
          bandwidthHz: radioParams.bandwidthHz,
          codingRate: radioParams.codingRate,
        ),
      );

  /// The firmware's own timeout model for a single outgoing datagram:
  /// `500 + 16 * airtime` flooded,
  /// `500 + (airtime * 6 + 250) * (hops + 1)` direct.
  int firmwareEstimateMs({required int payloadBytes}) {
    final airMs = airtimeFor(payloadBytes).inMilliseconds;
    if (flooded || hops == null) return 500 + 16 * airMs;
    return 500 + (airMs * 6 + 250) * ((hops ?? 0) + 1);
  }

  /// Realistic round-trip airtime: request + response, each relayed the
  /// same number of times, plus a small jitter allowance.
  Duration estimatedRoundTrip({
    required int requestBytes,
    required int responseBytes,
  }) {
    final total = airtimeFor(requestBytes) + airtimeFor(responseBytes);
    final stride = flooded ? 3 : (hops ?? 1) + 1;
    final jitterMs = flooded ? 500 : 300;
    return total * stride + Duration(milliseconds: jitterMs);
  }

  /// Timeout for one REQ/RESPONSE exchange.
  ///
  /// Takes the larger of the firmware estimate for the request and the
  /// airtime-based round-trip, scales by [safetyFactor], then clamps to
  /// [floor]/[cap]. Floors keep fast links exactly where they were.
  Duration responseTimeout({
    required int requestBytes,
    required int responseBytes,
    Duration floor = const Duration(seconds: 3),
    Duration cap = const Duration(seconds: 90),
  }) {
    final firmware = Duration(
        milliseconds: firmwareEstimateMs(
      payloadBytes: requestBytes,
    ));
    final roundTrip = estimatedRoundTrip(
      requestBytes: requestBytes,
      responseBytes: responseBytes,
    );
    final base = firmware > roundTrip ? firmware : roundTrip;
    final scaled = base * safetyFactor;
    if (scaled < floor) return floor;
    if (scaled > cap) return cap;
    return scaled;
  }

  /// Timeout for a remote admin CLI read/write, whose reply is a
  /// `TXT_MSG` datagram (~170 B worst case).
  Duration cliTimeout({
    Duration floor = const Duration(seconds: 15),
    Duration cap = const Duration(seconds: 90),
  }) =>
      responseTimeout(
        requestBytes: 64,
        responseBytes: 170,
        floor: floor,
        cap: cap,
      );

  /// Delay between queued ops.
  ///
  /// Zero-hop keeps today's rule (one max-packet airtime + 60 ms commit
  /// margin). Each relay hop adds half an airtime, which matches the
  /// companion-queue + node-commit evidence from the bench (1.5x at 1 hop).
  Duration opSpacing({required int payloadBytes}) =>
      spacingForRawBytes(payloadBytes);

  /// Delay after sending one packet whose raw on-air size is [rawBytes].
  ///
  /// Priced per packet, not at the 184-byte worst case: a COPY or ASK
  /// packet is a fraction of a literal's airtime, and at a duty-capped
  /// preset the old uniform spacing charged every packet the maximum
  /// packet's slot (10.5 s for a 0.29 s COPY at UK 10%). The duty floor
  /// is per-packet airtime over the duty budget, so a mixed stream still
  /// averages exactly the budget; the pipeline term keeps the measured
  /// 1.5x-per-hop commit margin. With no duty known this reduces to the
  /// legacy spacing for that packet size.
  Duration spacingForRawBytes(int rawBytes) {
    final air = airtimeFor(rawBytes);
    final stride = flooded ? 1 : (hops ?? 1);
    var candidate = air +
        Duration(
          microseconds: (air.inMicroseconds * stride ~/ 2) + 60000,
        );
    if (candidate < opSpacingFloor) candidate = opSpacingFloor;
    final duty = _effectiveDuty;
    if (duty != null) {
      // Sustained-rate floor: never offer TX faster than the budget
      // refills, or the companion/relay queue grows without bound and
      // delayed replies masquerade as timeouts (the UK 10% snowball).
      final dutyFloor =
          Duration(microseconds: (air.inMicroseconds / duty).round());
      if (dutyFloor > candidate) candidate = dutyFloor;
    }
    return candidate;
  }

  /// Ops per window so a window fits roughly one [budget] of spacing.
  int windowSizeFor({
    required int payloadBytes,
    Duration budget = const Duration(seconds: 30),
  }) {
    final spacing = opSpacing(payloadBytes: payloadBytes);
    final count = budget.inMilliseconds ~/ spacing.inMilliseconds;
    return count.clamp(4, 16);
  }

  /// Extra cheap [OP_ASK]s spent after a window before re-broadcasting.
  int get maxReasks => isSlow ? 2 : 1;

  /// Settle between the last op of a window and the first ask.
  Duration get askSettle {
    final spacing = airtimeFor(184);
    final stride = flooded ? 1 : (hops ?? 1);
    return spacing * (1 + stride) + const Duration(milliseconds: 100);
  }
}

/// Sustained duty fraction for a firmware airtime factor sent scaled by
/// 1000 (`TuningParams.airtimeFactorMs`): duty = 1/(1+factor). Factor 0
/// means 100% (no firmware limit).
double dutyCycleForAirtimeFactorMs(int airtimeFactorMs) =>
    1.0 / (1.0 + airtimeFactorMs / 1000.0);

/// Duty the pacing should respect for a companion with [tuning]: its own
/// airtime-factor duty, capped at the 50% firmware default every relay
/// and target runs (their factors are not readable from here, and every
/// packet is forwarded by a relay whenever hops > 0).
double pacingDutyCycle(TuningParams tuning) {
  final duty = dutyCycleForAirtimeFactorMs(tuning.airtimeFactorMs);
  return duty > 0.5 ? 0.5 : duty;
}

/// Companion-authoritative timeout: `RESP_CODE_SENT.estTimeoutMs` already
/// knows the stored path and preset. A zero value (fakes, old firmware)
/// keeps the configured timeout.
Duration effectiveTimeout(Duration configured, int estTimeoutMs) {
  if (estTimeoutMs <= 0) return configured;
  final fromFirmware = Duration(milliseconds: estTimeoutMs) * 1.25;
  return fromFirmware > configured ? fromFirmware : configured;
}
