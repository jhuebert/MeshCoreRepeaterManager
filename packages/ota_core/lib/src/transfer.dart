import 'dart:async';
import 'dart:typed_data';

import 'package:device_link/device_link.dart';
import 'package:mesh_protocol/mesh_protocol.dart';

import 'delta.dart';
import 'wire.dart';

/// Phase of the transfer, for progress display.
enum TransferPhase { arming, sending, done, failed }

/// Progress snapshot for the UI. Counted in wire packets.
class TransferProgress {
  const TransferProgress({
    required this.phase,
    required this.opsApplied,
    required this.opsTotal,
    required this.packetsSent,
    required this.literalBytesSent,
    required this.retries,
    required this.elapsed,
    this.opsThisRun,
    this.effectiveWindowSize,
    this.duplicateOps = 0,
    this.failedAsks = 0,
    this.opsSent,
    this.uniqueLiteralBytesSent,
    this.literalBytesTotal,
  });

  final TransferPhase phase;

  /// Ops the node reports applied (`next_expected - 1`), or null before the
  /// first report. START counts as op 0.
  final int? opsApplied;

  final int opsTotal;
  final int packetsSent;

  /// Total LITERAL payload bytes handed to the radio (includes re-sends).
  final int literalBytesSent;

  final int retries;

  /// Op frames broadcast a second time. Zero for progress built outside a
  /// live transfer.
  final int duplicateOps;

  /// Asks that got no OP_REPORT. Zero for progress built outside a live
  /// transfer.
  final int failedAsks;

  final Duration elapsed;

  /// Ops applied since this run started. On a resume this excludes the prefix
  /// the node already held, and pairs with [elapsed] for a truthful rate.
  /// Null for progress built without a resume (tests, other callers).
  final int? opsThisRun;

  /// Window the sender will use for the next window, after AIMD adaptation
  /// for this window. Null for progress built outside a live transfer.
  final int? effectiveWindowSize;

  /// Distinct stream ops handed to the radio at least once, excluding OP_END.
  /// Re-sends do not advance it. Null for progress built outside a live
  /// transfer.
  final int? opsSent;

  /// Literal payload bytes handed to the radio at least once, counted smoothly
  /// across compressed chunks and never including re-sends. The fixed
  /// counterpart is [literalBytesTotal]. Null for progress built outside a live
  /// transfer.
  final int? uniqueLiteralBytesSent;

  /// Literal payload bytes in the stream once. Unlike the historical
  /// [literalBytesSent] counter this is fixed for the whole transfer, so a
  /// progress line never grows its own total when bytes are re-sent. Null for
  /// progress built outside a live transfer.
  final int? literalBytesTotal;

  double? get fraction {
    final applied = opsApplied;
    if (applied == null || opsTotal == 0) return null;
    // The node's watermark can pass the last op: OP_END is applied (and bumps
    // next_expected) without being part of the op count. A progress bar that
    // reads 100.1% is a bug, not extra progress.
    return (applied / opsTotal).clamp(0.0, 1.0);
  }
}

/// Result of a completed transfer.
class TransferResult {
  const TransferResult({
    required this.packetsSent,
    required this.retries,
    required this.elapsed,
    required this.uniqueOps,
    required this.duplicateOps,
    required this.literalBytesSent,
    required this.uniqueLiteralBytes,
    required this.failedAsks,
  });

  final int packetsSent;
  final int retries;

  /// Asks that got no OP_REPORT. Counted separately from [retries], which
  /// also mixes in re-broadcast ops.
  final int failedAsks;
  final Duration elapsed;

  /// Op frames that make up the image, sent once each (`OP_START` excluded).
  final int uniqueOps;

  /// Op frames broadcast a second (or further) time, i.e. recovered from a gap.
  final int duplicateOps;

  /// Op packets relative to the minimum: 1.0 means each frame went out once.
  double get opAmplification =>
      uniqueOps == 0 ? 1.0 : (uniqueOps + duplicateOps) / uniqueOps;

  /// LITERAL bytes handed to the radio, including every re-send.
  final int literalBytesSent;

  /// LITERAL bytes that make up the image once.
  final int uniqueLiteralBytes;

  /// How many times each literal byte was broadcast on average: 1.0 is
  /// perfect, 2.0 means every byte went out twice. This is the efficiency
  /// measure that matters — airtime is bytes, and a byte sent twice is a byte
  /// the mesh could have used.
  double get amplification =>
      uniqueLiteralBytes == 0 ? 1.0 : literalBytesSent / uniqueLiteralBytes;

  /// Whole-number form for display: "1.07x".
  String get amplificationLabel => '${amplification.toStringAsFixed(2)}x';

  /// Re-broadcast ops per KiB of unique literal payload: the headline
  /// congestion metric, independent of image size.
  double get resendsPerKb =>
      uniqueLiteralBytes <= 0 ? 0.0 : duplicateOps * 1024 / uniqueLiteralBytes;
}

class OtaTransferException implements Exception {
  OtaTransferException(this.message);

  final String message;

  @override
  String toString() => 'OtaTransferException: $message';
}

/// Contact with the node (or with the companion carrying the transfer) was
/// lost: the asks went unanswered past [OtaTransfer.maxRetriesPerWindow], the
/// node answered but never acknowledged a window past
/// [OtaTransfer.maxResendRounds], or the link itself reported a
/// timeout/disconnect while sending.
///
/// This is not a definite failure: the node keeps whatever staged bytes it
/// committed, so a caller can pause and resume from its watermark instead of
/// aborting. It extends [OtaTransferException] so existing handlers keep
/// working; callers that can pause should distinguish it by type, never by
/// message text. [cause] carries the underlying link error when there is one.
class OtaContactLostException extends OtaTransferException {
  OtaContactLostException(super.message, {this.cause});

  final Object? cause;

  @override
  String toString() => cause == null
      ? 'OtaContactLostException: $message'
      : 'OtaContactLostException: $message ($cause)';
}

/// The `ota stage` contract the operator armed, handed to the transfer
/// verbatim. The node arms exactly this image and nothing else.
class OtaStartContract {
  const OtaStartContract({
    required this.imageSize,
    required this.imageSha256,
    required this.targetId,
    required this.token,
  });

  final int imageSize;
  final List<int> imageSha256;

  /// 4-byte target id (`sha256(pio_env)[0..3]` LE — see
  /// [targetIdForEnvironment]).
  final int targetId;

  /// The arm token from the `ota stage` reply.
  final int token;
}

/// The DIRECT route to the target node, as stored in the companion.
///
/// Binary requests (`CMD_SEND_BINARY_REQ`) have no per-packet path field: the
/// companion routes the REQ datagram to [contact] using its own stored
/// record. An explicit path is therefore applied as a companion-side contact
/// update (see `RadioLink.setContactPath`), not as a per-packet field —
/// [manual] flags a route the caller asked for by hand so the update is
/// pushed instead of silently ignored.
class OtaRoute {
  const OtaRoute({
    required this.path,
    required this.encodedPathLen,
    this.manual = false,
  });

  /// Route on the wire (consumed hop by hop). Empty = zero hop.
  final Uint8List path;

  /// Encoded path_len byte for [path].
  final int encodedPathLen;

  /// True when the caller built this route by hand ([parsePathList]) rather
  /// than from the companion's stored record — callers should push it into
  /// the companion via `setContactPath` before the transfer.
  final bool manual;

  /// Zero-hop route.
  OtaRoute.zeroHop({this.manual = false})
      : path = Uint8List(0),
        encodedPathLen = 0;

  /// Build the route from a comma-separated path list (`c0ff,c1,c2`).
  /// "0" means zero-hop. Throws when malformed.
  static OtaRoute parsePathList(String input) {
    final trimmed = input.trim();
    if (trimmed.isEmpty) return OtaRoute.zeroHop();
    if (trimmed == '0') {
      return OtaRoute.zeroHop(manual: true); // meshcli convention
    }
    final parts = trimmed
        .split(',')
        .map((p) => p.trim())
        .where((p) => p.isNotEmpty)
        .toList();
    if (parts.isEmpty || parts.length > 63) {
      throw OtaTransferException('path must contain 1-63 comma-separated hops');
    }
    if (int.tryParse(parts[0], radix: 16) == null) {
      throw OtaTransferException('path hops must be hexadecimal');
    }
    final hashSize = parts[0].length ~/ 2;
    if (parts[0].length.isOdd || hashSize < 1 || hashSize > 3) {
      throw OtaTransferException(
          'path hop size must be 1-3 bytes (2-6 hex digits)');
    }
    final path = <int>[];
    for (final part in parts) {
      if (part.length != parts[0].length) {
        throw OtaTransferException('all path hops must have the same size');
      }
      final bytes = _hexBytes(part);
      path.addAll(bytes);
      if (path.length > maxPathSize) {
        throw OtaTransferException('path exceeds $maxPathSize bytes');
      }
    }
    return OtaRoute(
      path: Uint8List.fromList(path),
      encodedPathLen: PathUtils.encodePathLen(hashSize, parts.length),
      manual: true,
    );
  }

  static List<int> _hexBytes(String hex) {
    final out = <int>[];
    for (var i = 0; i < hex.length; i += 2) {
      final byte = int.tryParse(hex.substring(i, i + 2), radix: 16);
      if (byte == null) throw OtaTransferException('invalid path hop "$hex"');
      out.add(byte);
    }
    return out;
  }

  /// Build the route from a contact's DIRECT path. Throws when the contact
  /// has no direct route.
  factory OtaRoute.fromContactPath({
    required int outPathLen,
    required Uint8List outPath,
  }) {
    if (outPathLen == 0xFF || outPathLen < 0) {
      throw OtaTransferException(
          'contact has no direct route. Set the route first');
    }
    final byteLength = PathUtils.getByteLength(outPathLen);
    if (outPath.length < byteLength) {
      throw OtaTransferException('contact path is truncated');
    }
    final path = Uint8List.fromList(outPath.sublist(0, byteLength));
    return OtaRoute(
      path: path,
      encodedPathLen: outPathLen,
    );
  }
}

/// The wire-ready op stream derived from a [computeDelta] result.
///
/// Seq numbering is assigned here: START is seq 0; each op takes the next
/// seq; OP_END is last. LITERALs are split to [otaLiteralChunk] bytes.
///
/// Protocol gotcha (mirrors the firmware): every applied op advances the
/// node's `next_expected` watermark, OP_END included (`if (_state !=
/// State::Error) _expect++;`). OP_END is not one of the ops the app counts, so
/// once the whole stream has landed the report is `frames.length + 1` — the
/// engine waits for that watermark, so a dropped OP_END is re-sent like any
/// other lost op instead of being mistaken for completion. The reported
/// figure is clamped for display. The following `ota status` poll
/// (state=ready) still confirms the SHA gate passed, which the app must do
/// anyway.
class WireOps {
  WireOps(this.frames);

  /// Op frames in seq order (START is not included; it is armed separately).
  final List<Uint8List> frames;

  /// The `next_expected` value the node reports once every op except
  /// OP_END has been applied.
  int get completeNextExpected => frames.length;

  /// LITERAL payload bytes in the stream exactly once — the useful work.
  /// Sent bytes divided by this is the broadcast amplification.
  late final int uniqueLiteralBytes = frames.fold<int>(0, (sum, f) {
    if (f.length < 7) return sum;
    if (f[2] == otaOpLiteral) return sum + (f[5] | (f[6] << 8));
    if ((f[2] == otaOpLiteralZ || f[2] == otaOpStreamChunk) &&
        (f[11] & otaLzStart) != 0) {
      return sum + (f[5] | (f[6] << 8) | (f[7] << 16) | (f[8] << 24));
    }
    return sum;
  });
}

/// Derive the wire-ready op stream from delta ops.
///
/// [literalChunk] is the most data bytes one OP_LITERAL may carry. The default
/// is the pure on-air maximum, but an op sent through a stock companion must
/// fit the companion's frame (see [otaLiteralChunkForBinaryReq]), which is
/// always the tighter bound — an oversized frame is dropped silently by the
/// companion, so the op never lands and the transfer stalls.
WireOps wireOpsFor(List<DeltaOp> ops,
    {int literalChunk = otaLiteralChunk, int lzMaxData = otaLzMaxData}) {
  assert(literalChunk >= 1 && literalChunk <= otaLiteralChunk);
  // Compressed chunks (LZ and stream alike) ride the same envelope as a
  // literal: the chunk cap is the LZ cap bounded by what fits this
  // literalChunk, so a small companion frame limit shrinks every
  // encoding, never just raw literals.
  final lzDataChunk = (literalChunk - (otaLzBodyOverhead - 2)) < lzMaxData
      ? literalChunk - (otaLzBodyOverhead - 2)
      : lzMaxData;
  final dataChunk = lzDataChunk < 1 ? 1 : lzDataChunk;
  final frames = <Uint8List>[];
  var seq = 1;
  for (final op in ops) {
    switch (op) {
      case CopyOp(:final baseOffset, :final length):
        frames.add(buildCopy(seq: seq, baseOffset: baseOffset, length: length));
        seq++;
      case LiteralOp(:final data):
        var offset = 0;
        while (offset < data.length) {
          final end = offset + literalChunk;
          frames.add(buildLiteralChunk(
            seq: seq,
            data: Uint8List.sublistView(
                data, offset, end > data.length ? data.length : end),
          ));
          seq++;
          offset += literalChunk;
        }
      case CompressedLiteralOp(:final compressed, :final originalLength):
        var offset = 0;
        while (offset < compressed.length) {
          final end = offset + dataChunk > compressed.length
              ? compressed.length
              : offset + dataChunk;
          var flags = 0;
          if (offset == 0) flags |= otaLzStart;
          if (end >= compressed.length) flags |= otaLzEnd;
          frames.add(buildLiteralZChunk(
            seq: seq,
            originalLength: originalLength,
            compressedTotal: compressed.length,
            flags: flags,
            data: Uint8List.sublistView(compressed, offset, end),
          ));
          seq++;
          offset = end;
        }
      case StreamBlockOp(:final compressed, :final originalLength):
        var offset = 0;
        while (offset < compressed.length) {
          final end = offset + dataChunk > compressed.length
              ? compressed.length
              : offset + dataChunk;
          var flags = 0;
          if (offset == 0) flags |= otaLzStart;
          if (end >= compressed.length) flags |= otaLzEnd;
          frames.add(buildStreamChunk(
            seq: seq,
            originalLength: originalLength,
            compressedTotal: compressed.length,
            flags: flags,
            data: Uint8List.sublistView(compressed, offset, end),
          ));
          seq++;
          offset = end;
        }
    }
  }
  frames.add(buildEnd(seq: seq));
  return WireOps(frames);
}

/// Windowed op-stream sender over REQ/RESPONSE datagrams.
///
/// Each op travels as a binary request (`CMD_SEND_BINARY_REQ`) to the node:
/// the companion encrypts `tag(4) | REQ_TYPE_OTA | OTA frame` as an ordinary
/// direct REQ, intermediate nodes forward it untouched, and the node answers
/// an OP_ASK with an OP_REPORT inside the RESPONSE (surfaced as
/// `PUSH_CODE_BINARY_RESPONSE`). The node applies ops strictly in seq order
/// and drops anything else, so recovery is "re-send from next_expected" after
/// each ask.
class OtaTransfer {
  /// [prebuiltOps] replays an op stream saved before a crash. It must be the
  /// exact stream the node was armed with: the node applies by sequence number,
  /// and the app persists the frames at arm time so a reconnect can pick up at
  /// the node's `next_expected` without rebuilding the plan.
  OtaTransfer({
    required this.link,
    required this.contact,
    required this.contract,
    required this.ops,
    WireOps? prebuiltOps,
    int? windowSize,
    Duration? askTimeout,
    this.maxRetriesPerWindow = 12,
    Duration? opSpacing,
    this.resumeFrom = 1,
    int cumulativeRetries = 0,
    int cumulativeDuplicateOps = 0,
    int cumulativeFailedAsks = 0,
    Duration? askSettle,
    int? maxReasks,
    this.maxResendRounds = 12,
    this.companionFrameLimit = otaStockCompanionFrameLimit,
    this.shouldCancel,
    this.selectiveAck = false,
    this.adaptivePacing = true,
    this.onLog,
    RouteTimingPolicy? timing,
  })  : timing = timing,
        windowSize = windowSize ??
            timing?.windowSizeFor(payloadBytes: otaMaxPayload) ??
            12,
        askTimeout = askTimeout ??
            timing?.responseTimeout(
              requestBytes: 32,
              responseBytes: 48,
              floor: const Duration(seconds: 10),
            ) ??
            const Duration(seconds: 10),
        opSpacing = opSpacing ??
            timing?.opSpacing(payloadBytes: otaMaxPayload) ??
            const Duration(milliseconds: 25),
        askSettle =
            askSettle ?? timing?.askSettle ?? const Duration(milliseconds: 250),
        maxReasks = maxReasks ?? timing?.maxReasks ?? 1,
        assert(windowSize == null || windowSize >= 1),
        opsAtResume = resumeFrom > 1 ? resumeFrom - 1 : 0,
        wireOps = prebuiltOps ??
            wireOpsFor(ops,
                literalChunk: otaLiteralChunkForBinaryReq(
                    frameLimit: companionFrameLimit)) {
    _effectiveWindowSize = this.windowSize;
    _effectiveOpSpacing = this.opSpacing;
    _spacingFloor = this.opSpacing;
    // Slow or multi-hop timing opens at a small window and ramps up
    // through clean windows: opening at the ceiling guarantees a stall
    // (and a go-back-N resend) on any constrained link, and the ramp
    // costs little on a healthy one.
    final routeTiming = this.timing;
    if (routeTiming != null && routeTiming.isSlow && this.windowSize > 4) {
      _effectiveWindowSize = 4;
    }
    retries = cumulativeRetries;
    _duplicateOps = cumulativeDuplicateOps;
    failedAsks = cumulativeFailedAsks;
    _frameLiteralWeights = _literalProgressWeights(wireOps.frames);
    _frameSent = List<bool>.filled(wireOps.frames.length, false);
    if (resumeFrom > 1) {
      // Include the already-sent prefix in the cumulative transfer metrics.
      // The session is still the same update: those bytes went out before the
      // link dropped and must count toward amplification.
      packetsSent = resumeFrom;
      final prefixEnd = (resumeFrom - 1).clamp(0, wireOps.frames.length);
      for (var i = 0; i < prefixEnd; i++) {
        final frame = wireOps.frames[i];
        if (frame.length >= 7 && frame[2] == otaOpLiteral) {
          literalBytesSent += frame[5] | (frame[6] << 8);
        } else if (frame.length > 9 &&
            (frame[2] == otaOpLiteralZ || frame[2] == otaOpStreamChunk) &&
            (frame[11] & otaLzStart) != 0) {
          literalBytesSent +=
              frame[5] | (frame[6] << 8) | (frame[7] << 16) | (frame[8] << 24);
        }
        _markFrameSent(i, frame);
      }
    }
  }

  /// Route/preset timing, when the caller derived it. Null keeps the
  /// legacy constants.
  final RouteTimingPolicy? timing;

  final RadioLink link;

  /// The contact this update targets. Binary requests route to it using the
  /// companion's stored record, so its public key scopes every request and
  /// the pubkey prefix on every `PUSH_CODE_BINARY_RESPONSE`.
  final Contact contact;

  final OtaStartContract contract;
  final List<DeltaOp> ops;

  final WireOps wireOps;

  /// Ops per window. The companion's raw-TX pool is small; keep this under
  /// it. Duty cycle, not the pool, is the real limiter. This is also the
  /// ceiling for AIMD adaptation: the effective window starts here and
  /// never exceeds it.
  final int windowSize;

  final Duration askTimeout;
  final int maxRetriesPerWindow;

  /// Small spacing between queued writes to spare the companion's TX pool.
  /// This is the policy spacing adaptation starts from and decays back to.
  final Duration opSpacing;

  /// AIMD adaptation of window, spacing and ask pacing from observed loss.
  /// False keeps the static policy window and spacing (bench comparisons).
  final bool adaptivePacing;

  /// Receives one line when the effective window changes, so bench and
  /// field logs show adaptation without new UI.
  final void Function(String)? onLog;

  int _effectiveWindowSize = 1;
  Duration _effectiveOpSpacing = Duration.zero;

  /// Largest window that has stalled this run, or null before the first
  /// stall. Growth back toward it is slowed (see [_growAfterCleanWindow])
  /// so a constrained link settles instead of sawtoothing.
  int? _stallCeiling;

  /// Hold depth reported by a selective-ack node; the effective window
  /// never grows past it. Null until a selective report arrives.
  int? _depthCap;

  /// Clean windows counted toward the next probe step above the fast
  /// recovery zone (3/4 of [_stallCeiling]).
  int _probeCleans = 0;

  /// Consecutive clean windows completed above the current [_stallCeiling].
  /// Sustained success means the link has genuinely recovered, so the
  /// ceiling is eventually relaxed instead of pinning growth for the whole
  /// run (a single stall early at a small window must not slow every later
  /// update forever).
  int _cleanAboveCeiling = 0;

  /// Clean windows above the ceiling before it is relaxed.
  static const int _ceilingRelaxCleans = 12;

  /// True once a ceiling has been relaxed after sustained clean windows.
  /// Growth stays slightly paced (two clean windows per step) rather than
  /// sprinting back to one per window, so a genuinely improved link recovers
  /// without forgetting the anti-sawtooth lesson entirely.
  bool _ceilingRelaxed = false;

  /// Spacing floor for decay: the policy spacing, raised by stalls
  /// (see [_shrinkWindow]) until the window proves itself above the
  /// stall ceiling.
  Duration _spacingFloor = Duration.zero;

  /// Window the next window will use. Starts at [windowSize] (small on
  /// slow/multi-hop timing), halves on loss (floor 1), grows by one per
  /// clean window up to the learned stall ceiling's probe zone.
  int get effectiveWindowSize => _effectiveWindowSize;

  /// Spacing currently applied between queued writes.
  Duration get effectiveOpSpacing => _effectiveOpSpacing;

  /// Delay after sending [otaFrame] under the current timing policy.
  ///
  /// With route timing, each frame is priced at its own raw on-air size
  /// ([RouteTimingPolicy.spacingForRawBytes]) and the AIMD adaptation
  /// scales that price by the same ratio it applies to the policy
  /// spacing, so a widened-after-stall spacing stays widened for small
  /// frames too. Without timing, the flat [effectiveOpSpacing] applies.
  /// Exposed for bench comparisons and tests.
  Duration spacingAfterFrame(Uint8List otaFrame) {
    final policy = timing;
    if (policy == null || opSpacing <= Duration.zero) {
      return _effectiveOpSpacing;
    }
    final raw =
        otaRawPacketBytes(otaFrame.length, pathBytes: policy.pathBytesTotal);
    final base = policy.spacingForRawBytes(raw);
    final scaledMicros = base.inMicroseconds *
        _effectiveOpSpacing.inMicroseconds ~/
        opSpacing.inMicroseconds;
    return Duration(microseconds: scaledMicros);
  }

  /// Ask timeout currently in force: the configured [askTimeout] raised
  /// to 1.5x the slowest report round trip observed this run (capped at
  /// 90 s). A link that slows down mid-transfer (duty deferral building
  /// up, a relay queue draining) teaches the next ask to wait for it
  /// instead of paying a failed ask and a shrink for a reply that was
  /// merely late. The companion's own estimate still wins when larger
  /// (see [_ask]).
  Duration get effectiveAskTimeout {
    final raised = _observedAskWait;
    return raised > askTimeout ? raised : askTimeout;
  }

  Duration _observedAskWait = Duration.zero;

  /// Cheap asks per window spent waiting for the node to catch up before one
  /// re-broadcast round. One is enough: it covers a node that is still
  /// committing the tail of the window, and waiting longer does not help when
  /// an op was genuinely lost — measured on hardware, extra patience just
  /// delayed the recovery that actually worked.
  final int maxReasks;

  /// Re-broadcast rounds per window before the transfer gives up. Each round
  /// re-sends only what the node reports missing.
  final int maxResendRounds;

  /// First op sequence to send, when resuming a session the node already has.
  ///
  /// The node reports `next_expected` and applies ops strictly in order, so a
  /// transfer interrupted by a lost link (a phone's BLE drop, a TCP reset)
  /// resumes by continuing from that seq — no re-arming, no re-sending what
  /// already landed. 1 means "start from the beginning".
  final int resumeFrom;

  /// How long to let the tail of a window finish transmitting and committing
  /// before the first ask. Asking too early is not an error — the node just
  /// reports a lower `next_expected` — but it invites a pointless re-send.
  final Duration askSettle;

  /// Largest companion transport frame this transfer may produce
  /// (`MAX_FRAME_SIZE` in the stock firmware, after the 3-byte serial header).
  /// Commands over this are dropped by the companion without an error, so the
  /// literal chunk size is derived from it. Raise it only for a transport
  /// known to carry more.
  final int companionFrameLimit;

  /// Checked alongside [cancel] at every op boundary — lets a UI bind a
  /// cancel flag without holding a reference to this engine.
  final bool Function()? shouldCancel;

  /// Ask with `OP_ASK_SACK` and re-send only the ops the node reports
  /// missing. Set it only for a node that advertises `otaFeatSack`: one that
  /// does not drops the ask unanswered, and the transfer fails for want of
  /// reports. The effective window is additionally capped at the hold
  /// depth the node reports, so no window outruns its buffer.
  ///
  /// Without it, a node drops every op that arrives past a gap, so one lost
  /// op costs the rest of its window. Over a lossy relay that is most of the
  /// airtime: on a route losing a third of its frames, a window of twelve
  /// re-sent from the first loss sends each op about twice.
  final bool selectiveAck;

  /// Without selective acks, a node still waiting on OP_END after
  /// [maxResendRounds] re-sends of OP_END alone is taken to be firmware
  /// from before v1.18.0-dev.8, which never advances its watermark past
  /// OP_END. The allowance is the full resend budget, not a couple of
  /// tries: a current node whose OP_END keeps being lost must not be
  /// mistaken for legacy firmware (its watermark looks identical), and
  /// a dozen consecutive lost ENDs is the implausible case, not two.
  /// Nodes with selective acks are all newer and get no such allowance:
  /// a lost OP_END there is re-sent until it lands or the budget ends.

  /// Awaited at a window boundary, before the next window is sent. Unlike
  /// `onProgress` (which is synchronous and only reports state), this lets a
  /// caller do ordered work — such as renewing the repeater's temporary radio
  /// window — without racing an in-flight op.
  Future<void> Function()? onWindowBoundary;

  int packetsSent = 0;
  int literalBytesSent = 0;
  int retries = 0;

  late final List<int> _frameLiteralWeights;
  late final List<bool> _frameSent;
  int _opsSent = 0;
  int _uniqueLiteralBytesSent = 0;

  /// Asks that got no OP_REPORT, counted separately from [retries].
  int failedAsks = 0;

  /// Ops the node had already applied when this run started. The stopwatch
  /// starts fresh on resume, so only ops beyond this mark may be used to
  /// measure the current rate.
  late final int opsAtResume;

  /// Op frames re-broadcast beyond their first transmission.
  int _duplicateOps = 0;

  final _sw = Stopwatch();
  bool _cancelRequested = false;
  Completer<OtaReport>? _reportWaiter;
  OtaReport? _lastReport;

  /// Watermark of the last progress emit, reused by the final emit before
  /// a throw so a pausing caller keeps the position it last reported.
  int? _lastOpsApplied;

  /// The START frame of this run, while the node has not yet answered.
  Uint8List? _start;

  /// Whether the node has answered any ask in this run.
  bool _heardNode = false;

  /// Tag the companion used for the OP_ASK currently outstanding, to match
  /// the `PUSH_CODE_BINARY_RESPONSE` a node sends back.
  int? _askTag;
  StreamSubscription<Uint8List>? _reportSub;
  void Function(TransferProgress)? onProgress;

  /// Request cancellation. The current write finishes (or fails); the caller
  /// decides whether to `ota abort` the staged slot afterwards.
  void cancel() => _cancelRequested = true;

  bool get cancelRequested => _cancelRequested;

  /// Run the transfer to completion. Throws [OtaTransferException] on failure
  /// (including cancellation — check [cancelRequested] to distinguish), or
  /// [OtaContactLostException] when contact was lost and the staged session
  /// can be resumed instead of aborted.
  Future<TransferResult> run({
    void Function(TransferProgress)? onProgress,
    Future<void> Function()? onWindowBoundary,
  }) async {
    this.onProgress = onProgress;
    this.onWindowBoundary = onWindowBoundary;
    _sw
      ..reset()
      ..start();
    _reportSub = link.pushes.listen(_onPush);
    _lastOpsApplied = null;
    try {
      if (resumeFrom > 1) {
        // Resuming: the node keeps its staged bytes and its arm is consumed.
        _emitProgress(
          phase: TransferPhase.sending,
          opsApplied: resumeFrom - 1,
          literalBytes: literalBytesSent,
        );
      }
      final start = buildStart(
        size: contract.imageSize,
        sha256: contract.imageSha256,
        targetId: contract.targetId,
        token: contract.token,
      );
      // Kept until the node first answers: an idle node answers no ask, so a
      // lost START would otherwise look like every later packet lost.
      _start = resumeFrom <= 1 ? start : null;
      _heardNode = false;
      if (resumeFrom <= 1) await _sendOp(start);

      // Send the stream in windows; after each window, ask for the report and
      // re-send from next_expected on any gap.
      var cursor = (resumeFrom - 1).clamp(0, wireOps.frames.length);
      while (cursor < wireOps.frames.length) {
        _throwIfCancelled();
        final windowEnd =
            (cursor + _effectiveWindowSize).clamp(0, wireOps.frames.length);
        for (var i = cursor; i < windowEnd; i++) {
          _throwIfCancelled();
          await _sendOp(wireOps.frames[i], opIndex: i + 1);
        }
        final windowStart = cursor;
        cursor = windowEnd;
        if (windowEnd >= wireOps.frames.length) {
          // Everything is on the radio. Let the UI explain why the bar is not
          // at 100% yet while the final acknowledgement is outstanding, instead
          // of leaving the last window's snapshot frozen on screen.
          _emitProgress(
            phase: TransferPhase.sending,
            opsApplied: _lastOpsApplied,
            literalBytes: literalBytesSent,
          );
        }
        final outcome = await _askUntilInSync(windowStart, cursor);
        if (outcome.cleanWindow) _growAfterCleanWindow();
        final applied = outcome.nextExpected;
        _emitProgress(
          phase: TransferPhase.sending,
          opsApplied: applied - 1, // next_expected counts START as applied
          literalBytes: literalBytesSent,
        );
        if (this.onWindowBoundary != null) await this.onWindowBoundary!();
        _throwIfCancelled();
      }
      return TransferResult(
        packetsSent: packetsSent,
        retries: retries,
        failedAsks: failedAsks,
        elapsed: _sw.elapsed,
        uniqueOps: wireOps.frames.length,
        duplicateOps: _duplicateOps,
        literalBytesSent: literalBytesSent,
        uniqueLiteralBytes: wireOps.uniqueLiteralBytes,
      );
    } catch (_) {
      // A window that fails partway (asks unanswered, resend rounds spent,
      // link lost, cancelled) increments the re-send counters after the
      // last progress emit. Emit once more with the current counts, at the
      // last reported watermark, so a caller pausing on the throw saves
      // them instead of stale window-end values.
      _emitProgress(
        phase: TransferPhase.sending,
        opsApplied: _lastOpsApplied,
        literalBytes: literalBytesSent,
      );
      rethrow;
    } finally {
      await _reportSub?.cancel();
      _reportSub = null;
      _reportWaiter = null;
      _sw.stop();
    }
  }

  /// Acknowledge a window: ask patiently first, re-broadcast only as a last
  /// resort.
  ///
  /// A stock companion acknowledges `sendRawPacket` when the packet is *queued*,
  /// not when it leaves the radio, and the node's flash write also stalls its
  /// receiver. So the first ask after a window can legitimately report a
  /// `next_expected` behind the window: those ops are in flight or still being
  /// committed, not lost. An ask costs ~25 bytes of airtime and a re-sent op
  /// ~180, so it is worth [maxReasks] asks before one re-broadcast round, and a
  /// round only re-sends from what the node reports missing.
  Future<({int nextExpected, bool cleanWindow})> _askUntilInSync(
      int windowStart, int windowEnd) async {
    // Every applied op advances the node's watermark, OP_END included, but the
    // op count the app displays excludes OP_END. A window ending at frame
    // `windowEnd` shows up as `windowEnd + 1` once applied, the final window
    // included (END applied makes it `frames.length + 1`) — so the test is
    // `>=`, never `==`, and a report at `frames.length` alone means END was
    // lost and still has to be re-sent.
    final target = windowEnd + 1;
    // First op of this window: what a stalled node still needs starts here.
    var missing = windowStart + 1;
    var stalledAsks = 0; // consecutive answers that showed no progress
    var consecutiveFailed = 0; // asks that got no answer at all, in a row
    var windowFailedAsks = 0;
    var answeredAsks = 0;
    var rounds = 0;
    var endResends = 0;
    var lastHave = 0;
    var progressAsks = 0;
    while (true) {
      _throwIfCancelled();
      if (rounds == 0 &&
          stalledAsks == 0 &&
          consecutiveFailed == 0 &&
          askSettle > Duration.zero) {
        await Future<void>.delayed(askSettle);
      }
      await _ask();
      final report = _lastReport;
      if (report == null) {
        retries++;
        failedAsks++;
        windowFailedAsks++;
        if (++consecutiveFailed > maxRetriesPerWindow) {
          throw OtaContactLostException(
              'no report from the node after $consecutiveFailed asks');
        }
        // Silence before the node has ever answered may be a START that
        // never arrived: the node is still idle, and idle nodes answer no
        // ask. Send it again; a node already staging ignores a second
        // START (true on current and production firmware alike).
        final start = _start;
        if (start != null &&
            !_heardNode &&
            (consecutiveFailed == 2 || consecutiveFailed % 4 == 0)) {
          await _sendOp(start);
          _duplicateOps++;
          retries++;
        }
        _shrinkWindow('ask unanswered');
        await _askBackoff(consecutiveFailed);
        continue;
      }
      answeredAsks++;
      consecutiveFailed = 0;
      _heardNode = true;
      if (report.selective) {
        // Never offer more ops than the node can hold past its gap. The
        // cap sticks: AIMD growth must not climb back over the depth.
        if (report.depth > 0) {
          _depthCap = report.depth;
          if (_effectiveWindowSize > report.depth) {
            _effectiveWindowSize = report.depth;
          }
        }
        if (report.nextExpected >= target) {
          return (
            nextExpected: report.nextExpected,
            cleanWindow: answeredAsks == 1 && windowFailedAsks == 0,
          );
        }
        // Progress is anything new arriving, applied or held: that is the
        // tail of the window still landing, worth one more ask before
        // re-sending into it.
        final have = _heldCount(report, windowEnd);
        if (report.nextExpected > missing || have > lastHave) {
          missing = report.nextExpected;
          lastHave = have;
          stalledAsks = 0;
          if (++progressAsks <= maxReasks) continue;
        }
        progressAsks = 0;
        if (++rounds > maxResendRounds) break;
        _shrinkWindow('window stalled');
        stalledAsks = 0;
        // Only the gaps, oldest first: the node applies in order, so the
        // first gap is the one that unblocks everything held behind it.
        for (var seq = report.nextExpected;
            seq <= windowEnd && seq <= wireOps.frames.length;
            seq++) {
          if (report.has(seq)) continue;
          _throwIfCancelled();
          await _sendOp(wireOps.frames[seq - 1], opIndex: seq);
          _duplicateOps++;
          retries++;
        }
        continue;
      }
      if (report.nextExpected >= target) {
        return (
          nextExpected: report.nextExpected,
          cleanWindow: answeredAsks == 1 && windowFailedAsks == 0,
        );
      }
      // Firmware that never advances past OP_END reports frames.length for
      // ever. Without selective acks the node may be that old: after
      // [maxResendRounds] re-sends of OP_END alone it is taken to be, and
      // the staged image is left to the status check that follows.
      if (report.nextExpected == wireOps.frames.length &&
          windowEnd >= wireOps.frames.length &&
          endResends >= maxResendRounds) {
        return (nextExpected: report.nextExpected, cleanWindow: false);
      }
      if (report.nextExpected > missing) {
        missing = report.nextExpected; // it committed more: it is catching up
        stalledAsks = 0;
        continue;
      }
      if (++stalledAsks <= maxReasks) continue;
      // Stalled: re-broadcast exactly what it does not have. An END-only
      // stall (everything applied but OP_END) draws on its own allowance
      // of [maxResendRounds] END re-sends (see the legacy check above),
      // even when earlier rounds in this window spent part of the budget.
      if (++rounds > maxResendRounds &&
          !(missing == wireOps.frames.length && endResends < maxResendRounds)) {
        break;
      }
      _shrinkWindow('window stalled');
      stalledAsks = 0;
      var resumeIdx = missing - 1;
      if (resumeIdx >= wireOps.frames.length) {
        return (nextExpected: missing, cleanWindow: false);
      }
      if (missing == wireOps.frames.length) endResends++;
      // Alternate rounds start one frame earlier. A retry that always sends the
      // same bytes in the same order can lock step with a periodic loss pattern
      // and never get through; one extra frame (which the node drops as an
      // already-applied seq) shifts the phase. Costs ~180 bytes only while
      // stalled.
      if (rounds.isOdd && resumeIdx > windowStart) resumeIdx--;
      for (var i = resumeIdx; i < windowEnd && i < wireOps.frames.length; i++) {
        _throwIfCancelled();
        await _sendOp(wireOps.frames[i], opIndex: i + 1);
        _duplicateOps++;
        retries++;
      }
    }
    throw OtaContactLostException('node did not acknowledge ops in this window '
        '(stalled at op $missing of $target)');
  }

  /// Seqs of this window a selective report shows the node holding past its
  /// gap.
  int _heldCount(OtaReport report, int windowEnd) {
    var n = 0;
    for (var seq = report.nextExpected + 1; seq <= windowEnd; seq++) {
      if (report.has(seq)) n++;
    }
    return n;
  }

  /// Halve the effective window (floor 1) and widen spacing 1.5x (cap 4x
  /// policy spacing) after a loss signal. Logs only a real window change.
  void _shrinkWindow(String reason) {
    if (!adaptivePacing) return;
    final before = _effectiveWindowSize;
    final stalled = reason == 'window stalled';
    if (stalled) {
      // Remember the size that just failed. Conditions change, so a later
      // stall simply re-records it; growth back toward it is slowed in
      // _growAfterCleanWindow instead of re-stalling at full speed.
      _stallCeiling = before;
      _probeCleans = 0;
      _cleanAboveCeiling = 0;
      _ceilingRelaxed = false;
    }
    // Halve a large window; step down by one from a small one, where
    // halving would throw away most of a rate that is already minimal
    // and a stall is as likely to be a single lost op as overload.
    final after = before > 6
        ? (before ~/ 2 < 1 ? 1 : before ~/ 2)
        : (before - 1 < 1 ? 1 : before - 1);
    _effectiveWindowSize = after;
    final widened =
        Duration(microseconds: _effectiveOpSpacing.inMicroseconds * 3 ~/ 2);
    final cap = Duration(microseconds: opSpacing.inMicroseconds * 4);
    _effectiveOpSpacing = widened > cap ? cap : widened;
    if (stalled && _effectiveOpSpacing > _spacingFloor) {
      _spacingFloor = _effectiveOpSpacing;
    }
    if (after != before) {
      onLog?.call('transfer window $before -> $after ($reason'
          '${stalled ? ', ceiling $before' : ''})');
    }
  }

  /// Grow by one toward the policy ceiling after a clean window, and decay
  /// spacing back toward policy spacing.
  ///
  /// After a stall the window first recovers quickly to 3/4 of the size
  /// that stalled, then probes upward one step per three clean windows:
  /// a link that stalled at 9 should cruise below it, not re-stall at 9
  /// every few minutes. Widened spacing decays by 1/4 only on cleans
  /// that grow the window (or at the policy ceiling), so probing cleans
  /// keep the protection a stall asked for instead of shedding it
  /// immediately.
  void _growAfterCleanWindow() {
    if (!adaptivePacing) return;
    final cap = _depthCap;
    if (cap != null && _effectiveWindowSize >= cap && cap < windowSize) {
      _decaySpacing();
      return;
    }
    if (_stallCeiling != null && _effectiveWindowSize > _stallCeiling!) {
      // Every clean window carried above the ceiling counts toward relaxing
      // it. The ceiling survives a lucky window or two (the anti-sprint
      // rule), but sustained success for a dozen windows means the link has
      // recovered: drop it and let growth resume at the normal rate.
      if (++_cleanAboveCeiling >= _ceilingRelaxCleans) {
        _stallCeiling = null;
        _probeCleans = 0;
        _cleanAboveCeiling = 0;
        _ceilingRelaxed = true;
        onLog?.call('transfer ceiling relaxed after sustained clean windows');
      }
    }
    if (_effectiveWindowSize >= windowSize) {
      _decaySpacing();
      return;
    }
    final ceiling = _stallCeiling;
    if (ceiling != null) {
      final fastCap = (ceiling * 3) ~/ 4;
      final cap = fastCap < 1 ? 1 : fastCap;
      if (_effectiveWindowSize >= cap && ++_probeCleans < 3) return;
      _probeCleans = 0;
    } else if (_ceilingRelaxed) {
      if (++_probeCleans < 2) return;
      _probeCleans = 0;
    }
    _decaySpacing();
    final before = _effectiveWindowSize;
    _effectiveWindowSize = before + 1;
    if (ceiling != null && _effectiveWindowSize > ceiling) {
      // The link just carried a window larger than the one that stalled,
      // so the sticky spacing floor has done its job. The ceiling itself
      // stays until sustained clean windows above it prove the link has
      // recovered: one clean window above it (easy on a link with scattered
      // random loss, where a larger window gets lucky) is weak evidence,
      // and forgetting it sent the window sprinting back to the policy
      // ceiling to stall there all over again. Growth above the fast
      // recovery zone stays one step per three clean windows; the next
      // stall re-records the ceiling.
      _spacingFloor = opSpacing;
    }
    onLog?.call('transfer window $before -> $_effectiveWindowSize '
        '(clean window)');
  }

  /// Decay spacing one step back toward its floor (by 1/4). The floor is
  /// the policy spacing, raised by stalls (see [_shrinkWindow]).
  void _decaySpacing() {
    final floor = _spacingFloor;
    final decayed =
        Duration(microseconds: _effectiveOpSpacing.inMicroseconds * 3 ~/ 4);
    _effectiveOpSpacing = decayed < floor ? floor : decayed;
  }

  /// Extra delay after the k-th consecutive unanswered ask: doubling per
  /// failure, capped at 8x policy spacing per ask, so the total added delay
  /// across the 13-ask failure threshold stays bounded. Cancellable, so a
  /// stop lands promptly in backoff.
  Future<void> _askBackoff(int consecutiveFailures) async {
    if (!adaptivePacing) return;
    if (_effectiveOpSpacing <= Duration.zero) return;
    final shift = consecutiveFailures > 3 ? 3 : consecutiveFailures;
    final scaled = Duration(
        microseconds: _effectiveOpSpacing.inMicroseconds * (1 << shift));
    final cap = Duration(microseconds: opSpacing.inMicroseconds * 8);
    await _waitCancellable(scaled > cap ? cap : scaled);
  }

  static const _cancelPoll = Duration(milliseconds: 10);

  Future<void> _waitCancellable(Duration delay) async {
    var remaining = delay;
    while (remaining > Duration.zero) {
      _throwIfCancelled();
      final chunk = remaining < _cancelPoll ? remaining : _cancelPoll;
      await Future<void>.delayed(chunk);
      remaining -= chunk;
    }
  }

  /// Send OP_ASK and wait for the corresponding OP_REPORT. Leaves [_lastReport]
  /// null when no report arrives within [askTimeout].
  Future<void> _ask() async {
    final waiter = Completer<OtaReport>();
    _reportWaiter = waiter;
    // The node answers an OP_ASK and nothing else, and only one ask is ever
    // in flight — a well-formed BINARY_RESPONSE for this contact is the
    // answer. The tag narrows it when known; the pubkey prefix (checked in
    // _onPush) scopes it to the target.
    _askTag = null;
    _lastReport = null;
    final ask = selectiveAck ? buildAskSack() : buildAsk();
    // The spacing delay after the ask send rides inside _sendOp; exclude
    // it from the round trip so the observed RTT is airtime, not pacing.
    final spacing = spacingAfterFrame(ask);
    final sw = Stopwatch()..start();
    final sent = await _sendOp(ask);
    _askTag = sent.tag;
    final wait = effectiveTimeout(effectiveAskTimeout, sent.estTimeoutMs);
    try {
      _lastReport = await waiter.future.timeout(wait);
      sw.stop();
      var rtt = sw.elapsed - spacing;
      if (rtt < Duration.zero) rtt = Duration.zero;
      final candidate = Duration(microseconds: rtt.inMicroseconds * 3 ~/ 2);
      final capped = candidate > const Duration(seconds: 90)
          ? const Duration(seconds: 90)
          : candidate;
      if (capped > _observedAskWait) {
        final before = effectiveAskTimeout;
        _observedAskWait = capped;
        final after = effectiveAskTimeout;
        if (after > before) {
          onLog?.call('ask timeout ${before.inMilliseconds}ms -> '
              '${after.inMilliseconds}ms (observed RTT)');
        }
      }
    } on TimeoutException {
      _lastReport = null;
    } finally {
      _reportWaiter = null;
    }
  }

  Future<BinaryRequestSent> _sendOp(Uint8List otaFrame, {int? opIndex}) async {
    final BinaryRequestSent sent;
    try {
      sent = await link.sendBinaryRequest(
          contact, [reqTypeOta, otaFrame.length, ...otaFrame]);
    } on DeviceCommandError catch (e) {
      // A link timeout or disconnect mid-transfer is lost contact, not a
      // definite refusal: the node may hold every op up to its watermark.
      // Definite device errors stay typed as they are so callers can fail
      // (and clean up) on them.
      if (e.kind == DeviceCommandErrorKind.timeout ||
          e.kind == DeviceCommandErrorKind.disconnected) {
        throw OtaContactLostException('lost contact with the companion',
            cause: e);
      }
      rethrow;
    }
    packetsSent++;
    if (otaFrame.length > 6 && otaFrame[2] == otaOpLiteral) {
      literalBytesSent += (otaFrame[5] | (otaFrame[6] << 8));
    } else if (otaFrame.length > 9 &&
        (otaFrame[2] == otaOpLiteralZ || otaFrame[2] == otaOpStreamChunk) &&
        (otaFrame[11] & otaLzStart) != 0) {
      literalBytesSent += otaFrame[5] |
          (otaFrame[6] << 8) |
          (otaFrame[7] << 16) |
          (otaFrame[8] << 24);
    }
    if (opIndex != null) _markFrameSent(opIndex - 1, otaFrame);
    final spacing = spacingAfterFrame(otaFrame);
    if (spacing > Duration.zero) {
      await Future<void>.delayed(spacing);
    }
    return sent;
  }

  void _onPush(Uint8List frame) {
    if (frame.isEmpty || frame[0] != pushCodeBinaryResponse) return;
    final report = parseBinaryResponse(frame,
        contactPubKey: contact.publicKey, askTag: _askTag);
    if (report == null) return;
    _lastReport = report;
    final waiter = _reportWaiter;
    if (waiter != null && !waiter.isCompleted) {
      _reportWaiter = null;
      waiter.complete(report);
    }
  }

  void _throwIfCancelled() {
    if (_cancelRequested || (shouldCancel?.call() ?? false)) {
      throw OtaTransferException('cancelled');
    }
  }

  void _markFrameSent(int index, Uint8List frame) {
    if (index < 0 || index >= _frameSent.length || _frameSent[index]) return;
    _frameSent[index] = true;
    _uniqueLiteralBytesSent += _frameLiteralWeights[index];
    if (frame.length > 2 && frame[2] != otaOpEnd) _opsSent++;
  }

  /// Split each compressed block's original byte count across its wire chunks,
  /// so progress advances with the chunks actually sent instead of jumping to
  /// the whole block on its START chunk (or past the total on a re-send).
  static List<int> _literalProgressWeights(List<Uint8List> frames) {
    final weights = List<int>.filled(frames.length, 0);
    var i = 0;
    while (i < frames.length) {
      final frame = frames[i];
      if (frame.length >= 7 && frame[2] == otaOpLiteral) {
        weights[i] = frame[5] | (frame[6] << 8);
        i++;
        continue;
      }
      if (frame.length >= 12 &&
          (frame[2] == otaOpLiteralZ || frame[2] == otaOpStreamChunk) &&
          (frame[11] & otaLzStart) != 0) {
        final original =
            frame[5] | (frame[6] << 8) | (frame[7] << 16) | (frame[8] << 24);
        final start = i;
        final chunkBytes = <int>[];
        while (i < frames.length) {
          final chunk = frames[i];
          if (chunk.length < 12 ||
              (chunk[2] != otaOpLiteralZ && chunk[2] != otaOpStreamChunk)) {
            break;
          }
          chunkBytes.add(chunk.length - otaFrameOverhead - otaLzBodyOverhead);
          final end = (chunk[11] & otaLzEnd) != 0;
          i++;
          if (end) break;
        }
        final totalChunks = chunkBytes.fold<int>(0, (sum, n) => sum + n);
        var assigned = 0;
        for (var k = 0; k < chunkBytes.length; k++) {
          final share = k == chunkBytes.length - 1
              ? original - assigned
              : totalChunks == 0
                  ? 0
                  : original * chunkBytes[k] ~/ totalChunks;
          assigned += share;
          weights[start + k] = share;
        }
        continue;
      }
      i++;
    }
    return weights;
  }

  void _emitProgress({
    required TransferPhase phase,
    required int? opsApplied,
    required int literalBytes,
  }) {
    // Total ops the node can report as applied: every frame but OP_END, which
    // advances the watermark without being one of them.
    final total = wireOps.frames.length - 1;
    _lastOpsApplied = opsApplied?.clamp(0, total);
    onProgress?.call(TransferProgress(
      phase: phase,
      opsApplied: _lastOpsApplied,
      opsTotal: total,
      packetsSent: packetsSent,
      literalBytesSent: literalBytes,
      retries: retries,
      elapsed: _sw.elapsed,
      duplicateOps: _duplicateOps,
      failedAsks: failedAsks,
      opsThisRun: opsApplied == null
          ? null
          : (opsApplied - opsAtResume).clamp(0, total),
      effectiveWindowSize: _effectiveWindowSize,
      opsSent: _opsSent,
      uniqueLiteralBytesSent: _uniqueLiteralBytesSent,
      literalBytesTotal: wireOps.uniqueLiteralBytes,
    ));
  }
}
