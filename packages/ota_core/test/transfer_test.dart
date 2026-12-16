import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:device_link/device_link.dart';
import 'package:mesh_protocol/mesh_protocol.dart';
import 'package:ota_core/ota_core.dart';
import 'package:test/test.dart';

/// Mirror of the fork firmware's op interpreter (examples/simple_repeater/
/// OtaUpdate.cpp) closely enough to validate the wire contract end to end:
/// strict seq order, pending-arm contract, bounds checks, SHA-256 gate at
/// OP_END. Any divergence here means the Dart wire code is wrong.
enum FakeNodeState { idle, staging, ready, error }

class FakeOtaNode {
  FakeOtaNode({
    required this.running,
    required this.slotSize,
    required this.targetId,
  });

  final Uint8List running;
  final int slotSize;
  final int targetId;

  FakeNodeState state = FakeNodeState.idle;
  int err = 0;
  int _expect = 1;
  int _written = 0;
  int _size = 0;
  List<int> _expectedSha = const <int>[];
  Uint8List _slot = Uint8List(0);
  int pendingSize = 0;
  List<int> pendingSha = const <int>[];
  int pendingToken = -1;

  /// Ops whose bytes have been written, i.e. what the node could report.
  int _received = 1;

  /// Ops committed per ask. Big by default (a commit is instant); a test can
  /// lower it to model a flash write that delays the watermark.
  int commitPerAsk = 1 << 30;
  int asks = 0;

  /// Firmware before v1.18.0-dev.8: OP_END stages the image but leaves the
  /// watermark where it was.
  bool legacyEnd = false;

  /// Lose the first OP_END on the air, as a lossy relay would.
  bool loseFirstEnd = false;

  /// Lose this many initial OP_END transmissions instead.
  int endsToLose = 0;
  int endsSeen = 0;

  /// Selective acks, as the firmware's `OTA_SACK_DEPTH`: 0 drops every op
  /// past a gap (a node without `otaFeatSack`); above 0 the node holds ops up
  /// to this many seqs ahead and answers `OP_ASK_SACK`.
  int sackDepth = 0;
  final _held = <int, Uint8List>{};
  int asksSack = 0;

  bool get stagingArmed =>
      state == FakeNodeState.staging || state == FakeNodeState.ready;
  int get nextExpected => _expect & 0xFFFF;
  Uint8List get stagedImage => Uint8List.sublistView(_slot, 0, _written);

  void arm({required int size, required List<int> sha256, required int token}) {
    pendingSize = size;
    pendingSha = sha256;
    pendingToken = token;
  }

  final _lzParts = <int>[];
  int _lzOrig = 0;
  final _streamParts = <int>[];
  int _streamOrig = 0;
  int _streamCompTotal = 0;

  /// Apply one inflated stream block's tokens to the staged slot, mirroring
  /// the firmware's token loop. False on any malformed token.
  bool _applyStreamTokens(List<int> plain) {
    int u16(int at) => plain[at] | (plain[at + 1] << 8);
    int u32(int at) =>
        plain[at] |
        (plain[at + 1] << 8) |
        (plain[at + 2] << 16) |
        (plain[at + 3] << 24);
    void copyFromBase(int off, int len) {
      _slot.setRange(_written, _written + len, running.sublist(off, off + len));
      _written += len;
    }

    var at = 0;
    while (at < plain.length) {
      final tok = plain[at];
      if (tok == 0xFF) {
        if (plain.length - at < 7) return false;
        final off = u32(at + 1);
        final len = u16(at + 5);
        if (off + len > running.length || _written + len > _size) {
          return false;
        }
        copyFromBase(off, len);
        at += 7;
      } else if (tok == 0xFE) {
        if (plain.length - at < 8) return false;
        final off = u32(at + 1);
        final tlen = u16(at + 5);
        final rc = plain[at + 7];
        if (off + tlen > running.length || _written + tlen > _size) {
          return false;
        }
        // Validate runs before writing any of the token.
        var rat = at + 8;
        var prevEnd = 0;
        final runs = <(int, int)>[];
        for (var r = 0; r < rc; r++) {
          if (plain.length - rat < 4) return false;
          final pos = u16(rat);
          final len = u16(rat + 2);
          if (len == 0 ||
              pos < prevEnd ||
              pos + len > tlen ||
              plain.length - rat < 4 + len) {
            return false;
          }
          runs.add((pos, len));
          prevEnd = pos + len;
          rat += 4 + len;
        }
        var cursor = 0;
        var rat2 = at + 8;
        for (final (pos, len) in runs) {
          if (pos > cursor) copyFromBase(off + cursor, pos - cursor);
          _slot.setRange(_written, _written + len,
              plain.sublist(rat2 + 4, rat2 + 4 + len));
          _written += len;
          cursor = pos + len;
          rat2 += 4 + len;
        }
        if (cursor < tlen) copyFromBase(off + cursor, tlen - cursor);
        at = rat2;
      } else if (tok == 0x00) {
        if (plain.length - at < 3) return false;
        final len = u16(at + 1);
        if (len == 0 || plain.length - at < 3 + len || _written + len > _size) {
          return false;
        }
        _slot.setRange(
            _written, _written + len, plain.sublist(at + 3, at + 3 + len));
        _written += len;
        at += 3 + len;
      } else {
        return false;
      }
    }
    return true;
  }

  List<Uint8List> handlePacket(Uint8List frame) {
    final body = unwrapFrame(frame);
    if (body == null) return const [];
    final op = body[2];
    if (op == otaOpAskSack) {
      if (sackDepth == 0 || !stagingArmed || body.length != 3) return const [];
      asksSack++;
      _expect = _expect + commitPerAsk > _received
          ? _received
          : _expect + commitPerAsk;
      var held = 0;
      for (var i = 0; i < sackDepth && i < 32; i++) {
        if (_held.containsKey(_expect + 1 + i)) held |= 1 << i;
      }
      return [
        buildOp(otaOpSackReport, body: [
          _expect & 0xFF,
          (_expect >> 8) & 0xFF,
          held & 0xFF,
          (held >> 8) & 0xFF,
          (held >> 16) & 0xFF,
          (held >> 24) & 0xFF,
          sackDepth,
        ]),
      ];
    }
    if (op == otaOpStart) _held.clear();
    final stream = op == otaOpCopy ||
        op == otaOpLiteral ||
        op == otaOpLiteralZ ||
        op == otaOpStreamChunk ||
        op == otaOpEnd;
    if (sackDepth > 0 && stream && stagingArmed && body.length >= 5) {
      final ahead = (body[3] | (body[4] << 8)) - _received;
      if (ahead >= 1 && ahead <= sackDepth) {
        _held[_received + ahead] = frame;
        return const [];
      }
    }
    final out = [..._handleInOrder(frame)];
    while (stagingArmed && _held.containsKey(_received)) {
      out.addAll(_handleInOrder(_held.remove(_received)!));
    }
    return out;
  }

  List<Uint8List> _handleInOrder(Uint8List frame) {
    final body = unwrapFrame(frame);
    if (body == null) {
      return const [];
    }
    final op = body[2];

    if (op == otaOpAsk) {
      if (!stagingArmed) return const [];
      asks++;
      // Work through the write queue: commit up to [commitPerAsk] received ops.
      final commitTo = _expect + commitPerAsk > _received
          ? _received
          : _expect + commitPerAsk;
      _expect = commitTo;
      return [
        buildOp(otaOpReport, body: [_expect & 0xFF, (_expect >> 8) & 0xFF]),
      ];
    }
    if (op == otaOpNop || op == otaOpReport) return const [];

    final seq = body[3] | (body[4] << 8);

    if (op == otaOpStart) {
      if (seq != 0) {
        err = 6;
        return const [];
      }
      if (state != FakeNodeState.idle) return const [];
      final bd = ByteData.sublistView(body, 5);
      final size = bd.getUint32(0, Endian.little);
      final sha = body.sublist(9, 41);
      final target = bd.getUint32(36, Endian.little);
      final token = bd.getUint32(40, Endian.big);
      if (target != targetId) {
        err = 1;
        return const [];
      }
      if (size == 0 || size > slotSize) {
        err = 3;
        return const [];
      }
      if (token != pendingToken ||
          size != pendingSize ||
          !_bytesEqual(sha, pendingSha)) {
        err = 7;
        return const [];
      }
      pendingToken = -1; // single use
      state = FakeNodeState.staging;
      _slot = Uint8List(size);
      _size = size;
      _written = 0;
      _expectedSha = List<int>.from(sha);
      _expect = 1;
      _received = 1;
      err = 0;
      return const [];
    }

    if (!stagingArmed) return const [];
    if (seq != _received) {
      return const []; // strictly in order; everything else is dropped
    }

    if (op == otaOpCopy) {
      final bd = ByteData.sublistView(body, 5);
      final baseOffset = bd.getUint32(0, Endian.little);
      final len = bd.getUint16(4, Endian.little);
      if (baseOffset + len > running.length || _written + len > _size) {
        err = 6;
        state = FakeNodeState.error;
        return const [];
      }
      _slot.setRange(_written, _written + len,
          running.sublist(baseOffset, baseOffset + len));
      _written += len;
      _received++;
      return const [];
    }

    if (op == otaOpLiteral) {
      final len = body[5] | (body[6] << 8);
      if (body.length < 7 + len || _written + len > _size) {
        err = 6;
        state = FakeNodeState.error;
        return const [];
      }
      _slot.setRange(_written, _written + len, body.sublist(7, 7 + len));
      _written += len;
      _received++;
      return const [];
    }

    if (op == otaOpLiteralZ) {
      final orig = body[5] | (body[6] << 8) | (body[7] << 16) | (body[8] << 24);
      final flags = body[11];
      if ((flags & otaLzStart) != 0) {
        _lzParts.clear();
        _lzOrig = orig;
      }
      _lzParts.addAll(body.sublist(12));
      _received++;
      if ((flags & otaLzEnd) != 0) {
        final plain = ZLibCodec(raw: true).decode(_lzParts);
        if (plain.length != _lzOrig || _written + _lzOrig > _size) {
          err = 9;
          state = FakeNodeState.error;
          return const [];
        }
        _slot.setRange(_written, _written + plain.length, plain);
        _written += plain.length;
        _lzParts.clear();
      }
      return const [];
    }

    if (op == otaOpStreamChunk) {
      final orig = body[5] | (body[6] << 8) | (body[7] << 16) | (body[8] << 24);
      final compTotal = body[9] | (body[10] << 8);
      final flags = body[11];
      if ((flags & otaLzStart) != 0) {
        _streamParts.clear();
        _streamOrig = orig;
        _streamCompTotal = compTotal;
      }
      _streamParts.addAll(body.sublist(12));
      _received++;
      if ((flags & otaLzEnd) != 0) {
        if (_streamParts.length != _streamCompTotal) {
          err = 9;
          state = FakeNodeState.error;
          return const [];
        }
        final plain = ZLibCodec(raw: true).decode(_streamParts);
        if (plain.length != _streamOrig || !_applyStreamTokens(plain)) {
          err = 9;
          state = FakeNodeState.error;
          return const [];
        }
        _streamParts.clear();
      }
      return const [];
    }

    if (op == otaOpEnd) {
      endsSeen++;
      if (endsSeen <= endsToLose || (loseFirstEnd && endsSeen == 1)) {
        return const [];
      }
      final digest = sha256.convert(stagedImage).bytes;
      if (_bytesEqual(digest, _expectedSha)) {
        state = FakeNodeState.ready;
        if (legacyEnd) return const [];
        // The firmware advances next_expected after every op that did not
        // error, OP_END included (`if (_state != State::Error) _expect++;`).
        // OP_END is not one of the ops the app counts, so the watermark ends
        // up one past the op count.
        _received++;
      } else {
        state = FakeNodeState.error;
        err = 4;
      }
      return const [];
    }

    return const [];
  }

  static bool _bytesEqual(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

const _testTargetId = 0x9F19BCD1; // Xiao_S3_WIO_repeater (sha256 prefix LE)

Uint8List _sha256Bytes(List<int> data) =>
    Uint8List.fromList(sha256.convert(data).bytes);

/// Ask the node for its watermark over a binary request, as a reconnecting
/// client would, and return it once the node answers. Null on no answer.
Future<int?> _askOnce(_Harness harness) async {
  int? staged;
  int? tag;
  final completer = Completer<int?>();
  late StreamSubscription<Uint8List> sub;
  sub = harness.link.pushes.listen((frame) {
    if (frame.isEmpty || frame[0] != pushCodeBinaryResponse) return;
    final report = parseBinaryResponse(frame,
        contactPubKey: targetContact.publicKey, askTag: tag);
    if (report != null && !completer.isCompleted) {
      staged = report.nextExpected;
      completer.complete(staged);
    }
  });
  try {
    final sent = await harness.link.sendBinaryRequest(
        targetContact, [reqTypeOta, buildAsk().length, ...buildAsk()]);
    tag = sent.tag;
    return await completer.future.timeout(const Duration(seconds: 1));
  } catch (_) {
    return staged;
  } finally {
    await sub.cancel();
  }
}

/// The target node's contact. The fake does not route by key — the prefix
/// exists so the transfer's pubkey-prefix filter on pushes has something
/// stable to match.
final Contact targetContact = Contact(
  publicKey: Uint8List.fromList(List<int>.generate(32, (i) => i + 1)),
  name: 'XiaoS3',
  advType: advTypeRepeater,
  outPathLen: 0,
);

/// `PUSH_CODE_BINARY_RESPONSE` as the companion emits it: code, reserved,
/// truncated sender pubkey, tag, then the response payload (the OP_REPORT
/// frame).
Uint8List binaryResponsePush(Contact contact, int tag, Uint8List report) =>
    Uint8List.fromList([
      pushCodeBinaryResponse,
      0,
      ...contact.publicKey.sublist(0, 6),
      tag & 0xFF,
      (tag >> 8) & 0xFF,
      (tag >> 16) & 0xFF,
      (tag >> 24) & 0xFF,
      ...report,
    ]);

Uint8List _mutate(Uint8List base, Random random, {int edits = 40}) {
  final target = Uint8List.fromList(base);
  for (var i = 0; i < edits; i++) {
    target[random.nextInt(target.length)] = random.nextInt(256);
  }
  return target;
}

class _Harness {
  _Harness();

  late FakeDeviceLink link;
  late FakeOtaNode node;

  /// Scripted air loss for adaptation tests. Return true to lose an outgoing
  /// OTA frame (the node never sees it), or to lose a response (the node
  /// answered, the app sees silence).
  bool Function(Uint8List frame)? dropOutgoing;
  bool Function(Uint8List frame)? dropResponse;

  void wire({
    required Uint8List base,
    required Uint8List target,
    int dropEveryNth = 0,
    int? dropPercent,
    int slotSize = 262144,
  }) {
    node =
        FakeOtaNode(running: base, slotSize: slotSize, targetId: _testTargetId);
    link = FakeDeviceLink(snr: 6.0, rssi: -70);
    if (dropEveryNth > 0) link.dropEveryNthTx = dropEveryNth;
    if (dropPercent != null) {
      // Scattered loss (deterministic): a strictly periodic pattern can lock
      // step with a fixed retry cadence, which real air loss never does.
      link.dropPredicate = (n) => (n * 2654435761) % 100 < dropPercent;
    }
  }

  OtaTransfer makeTransfer({
    required Uint8List target,
    required Uint8List base,
    int token = 0xBADC0FFE,
    int windowSize = 4,
    bool adaptivePacing = true,
    Duration opSpacing = Duration.zero,
    Duration askTimeout = const Duration(milliseconds: 200),
    void Function(String)? onLog,
    RouteTimingPolicy? timing,
    bool selectiveAck = false,
    List<DeltaOp>? customOps,
  }) {
    node.arm(
      size: target.length,
      sha256: _sha256Bytes(target),
      token: token,
    );
    link.binaryRequestHandler = (contact, reqData, tag) async {
      if (reqData.length >= 2 && reqData[0] == reqTypeOta) {
        final flen = reqData[1];
        if (reqData.length < 2 + flen) return;
        final frame = Uint8List.fromList(reqData.sublist(2, 2 + flen));
        if (dropOutgoing?.call(frame) ?? false) return;
        for (final response in node.handlePacket(frame)) {
          if (dropResponse?.call(frame) ?? false) continue;
          link.simulatePush(binaryResponsePush(contact, tag, response));
        }
      }
    };
    final ops = customOps ?? computeDelta(base, target).ops;
    return OtaTransfer(
      link: link,
      contact: targetContact,
      contract: OtaStartContract(
        imageSize: target.length,
        imageSha256: _sha256Bytes(target),
        targetId: _testTargetId,
        token: token,
      ),
      ops: ops,
      windowSize: windowSize,
      askTimeout: askTimeout,
      maxRetriesPerWindow: 32,
      opSpacing: opSpacing,
      askSettle: Duration.zero,
      adaptivePacing: adaptivePacing,
      onLog: onLog,
      timing: timing,
      selectiveAck: selectiveAck,
    );
  }
}

int _seqOf(Uint8List frame) => frame[3] | (frame[4] << 8);

Uint8List _patternImage(int length) =>
    Uint8List.fromList(List<int>.generate(length, (i) => (i * 31 + 7) & 0xFF));

/// Tokenize COPY/LITERAL ops the way the app's stream planner does, for
/// building stream-block fixtures.
Uint8List _tokenizeForTest(List<DeltaOp> ops) {
  final b = BytesBuilder();
  void u16(int v) => b.add([v & 0xFF, (v >> 8) & 0xFF]);
  void u32(int v) =>
      b.add([v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF, (v >> 24) & 0xFF]);
  for (final op in ops) {
    switch (op) {
      case CopyOp(:final baseOffset, :final length):
        b.addByte(0xFF);
        u32(baseOffset);
        u16(length);
      case LiteralOp(:final data):
        b.addByte(0x00);
        u16(data.length);
        b.add(data);
      default:
        throw StateError('unexpected op in fixture: $op');
    }
  }
  return b.takeBytes();
}

StreamBlockOp _streamBlockForTest(Uint8List plain) => StreamBlockOp(
    Uint8List.fromList(ZLibCodec(raw: true).encode(plain)), plain.length);

void main() {
  final random = Random(0xC0FFEE);

  test('a clean transfer stages the exact image', () async {
    final harness = _Harness();
    final base = Uint8List.fromList(
        List<int>.generate(8192, (i) => (i * 31 + 7) & 0xFF));
    final target = _mutate(base, random);
    harness.wire(base: base, target: target);
    final transfer = harness.makeTransfer(target: target, base: base);
    final progress = <TransferProgress>[];
    final result = await transfer.run(onProgress: progress.add);
    expect(harness.node.state, FakeNodeState.ready);
    expect(harness.node.stagedImage, target);
    expect(result.packetsSent, greaterThan(0));
    expect(progress, isNotEmpty);
    expect(progress.last.fraction, 1.0);
  });

  test('timing supplies the engine defaults', () async {
    final harness = _Harness();
    final base = Uint8List.fromList(
        List<int>.generate(8192, (i) => (i * 31 + 7) & 0xFF));
    final target = _mutate(base, random);
    harness.wire(base: base, target: target);
    harness.node.arm(
      size: target.length,
      sha256: _sha256Bytes(target),
      token: 0xBADC0FFE,
    );
    harness.link.binaryRequestHandler = (contact, reqData, tag) async {
      if (reqData.length >= 2 && reqData[0] == reqTypeOta) {
        final flen = reqData[1];
        if (reqData.length < 2 + flen) return;
        final frame = Uint8List.fromList(reqData.sublist(2, 2 + flen));
        for (final response in harness.node.handlePacket(frame)) {
          harness.link.simulatePush(binaryResponsePush(contact, tag, response));
        }
      }
    };
    final ops = computeDelta(base, target).ops;
    final transfer = OtaTransfer(
      link: harness.link,
      contact: targetContact,
      contract: OtaStartContract(
        imageSize: target.length,
        imageSha256: _sha256Bytes(target),
        targetId: _testTargetId,
        token: 0xBADC0FFE,
      ),
      ops: ops,
      timing: RouteTimingPolicy(
        radioParams: const RadioParams(
          frequencyHz: 926000000,
          bandwidthHz: 500000,
          spreadingFactor: 7,
          codingRate: 5,
        ),
        hops: 0,
      ),
    );
    expect(transfer.windowSize, greaterThan(0));
    final result = await transfer.run();
    expect(harness.node.state, FakeNodeState.ready);
    expect(result.packetsSent, greaterThan(0));
  });

  test('the window boundary hook is awaited between windows', () async {
    final harness = _Harness();
    final base = Uint8List.fromList(
        List<int>.generate(8192, (i) => (i * 31 + 7) & 0xFF));
    final target = _mutate(base, random);
    harness.wire(base: base, target: target);
    final transfer =
        harness.makeTransfer(target: target, base: base, windowSize: 2);
    final progress = <TransferProgress>[];
    var boundaries = 0;
    final result = await transfer.run(
      onProgress: progress.add,
      onWindowBoundary: () async {
        boundaries++;
        // An awaited boundary must finish before the next window is sent.
        await Future<void>.delayed(Duration.zero);
        expect(harness.node.nextExpected, greaterThan(0));
      },
    );
    expect(harness.node.state, FakeNodeState.ready);
    expect(boundaries, greaterThan(1));
    // One extra snapshot is emitted after the final window is queued, before
    // its acknowledgement, so the UI can explain the wait for confirmation.
    expect(progress.length, boundaries + 1);
    expect(result.uniqueOps, greaterThan(0));
  });

  test('progress never passes 100% once OP_END bumps the watermark', () async {
    final harness = _Harness();
    final base = Uint8List.fromList(
        List<int>.generate(8192, (i) => (i * 31 + 7) & 0xFF));
    final target = _mutate(base, random, edits: 400);
    harness.wire(base: base, target: target);
    final transfer = harness.makeTransfer(target: target, base: base);
    final progress = <TransferProgress>[];
    await transfer.run(onProgress: progress.add);

    // The node reports next_expected one past the op count after OP_END; the
    // app counts only the real ops, so the reported figure must be clamped.
    expect(harness.node.nextExpected, greaterThan(progress.last.opsTotal));
    for (final p in progress) {
      expect(p.fraction, isNotNull);
      expect(p.fraction, inInclusiveRange(0.0, 1.0));
      expect(p.opsApplied, inInclusiveRange(0, p.opsTotal));
    }
    expect(progress.last.fraction, 1.0);
  });

  test('stream progress advances per chunk with a fixed byte total', () async {
    final harness = _Harness();
    final source = Random(17);
    final target = Uint8List.fromList(
        List<int>.generate(1200, (_) => source.nextInt(256)));
    // A random payload keeps the compressed block above several wire chunks.
    final plain = BytesBuilder()
      ..addByte(0x00)
      ..add([target.length & 0xFF, (target.length >> 8) & 0xFF])
      ..add(target);
    final block = _streamBlockForTest(plain.takeBytes());
    expect(block.compressed.length, greaterThan(otaLzMaxData * 2));
    harness.wire(base: Uint8List(0), target: target);
    final transfer = harness.makeTransfer(
      target: target,
      base: Uint8List(0),
      windowSize: 2,
      customOps: [block],
    );
    final progress = <TransferProgress>[];
    await transfer.run(onProgress: progress.add);

    final total = transfer.wireOps.uniqueLiteralBytes;
    expect(total, block.originalLength);
    expect(progress, isNotEmpty);
    expect(progress.every((p) => p.literalBytesTotal == total), isTrue);
    expect(progress.every((p) => p.uniqueLiteralBytesSent! <= total), isTrue);
    // The first acknowledged chunk must not claim the whole block's bytes.
    final first = progress.firstWhere((p) => p.opsApplied != null);
    expect(first.uniqueLiteralBytesSent, greaterThan(0));
    expect(first.uniqueLiteralBytesSent, lessThan(total));
    for (var i = 1; i < progress.length; i++) {
      expect(progress[i].uniqueLiteralBytesSent!,
          greaterThanOrEqualTo(progress[i - 1].uniqueLiteralBytesSent!));
    }
    expect(progress.last.uniqueLiteralBytesSent, total);
    expect(progress.last.fraction, 1.0);
    // All ops are queued before the final acknowledgement; that snapshot must
    // be visible so the screen can say it is waiting for the repeater.
    expect(
        progress.any(
            (p) => p.opsSent == p.opsTotal && (p.opsApplied ?? 0) < p.opsTotal),
        isTrue);
  });

  test('a re-sent stream block start does not inflate progress bytes',
      () async {
    final harness = _Harness();
    final source = Random(29);
    final target = Uint8List.fromList(
        List<int>.generate(1200, (_) => source.nextInt(256)));
    final plain = BytesBuilder()
      ..addByte(0x00)
      ..add([target.length & 0xFF, (target.length >> 8) & 0xFF])
      ..add(target);
    final block = _streamBlockForTest(plain.takeBytes());
    harness.wire(base: Uint8List(0), target: target);
    var droppedStart = false;
    harness.dropOutgoing = (frame) {
      if (!droppedStart &&
          frame.length >= 12 &&
          frame[2] == otaOpStreamChunk &&
          (frame[11] & otaLzStart) != 0) {
        droppedStart = true;
        return true;
      }
      return false;
    };
    final transfer = harness.makeTransfer(
      target: target,
      base: Uint8List(0),
      windowSize: 2,
      customOps: [block],
    );
    final progress = <TransferProgress>[];
    final result = await transfer.run(onProgress: progress.add);

    expect(result.duplicateOps, greaterThan(0));
    final total = transfer.wireOps.uniqueLiteralBytes;
    expect(progress.every((p) => p.literalBytesTotal == total), isTrue);
    expect(progress.every((p) => p.uniqueLiteralBytesSent! <= total), isTrue);
    // The old inclusive counter saw the re-sent start again; the progress
    // counter must not.
    expect(progress.any((p) => p.literalBytesSent > p.uniqueLiteralBytesSent!),
        isTrue);
    expect(progress.last.uniqueLiteralBytesSent, total);
  });

  test('a resumed stream block counts only its applied chunks as sent',
      () async {
    final harness = _Harness();
    final source = Random(31);
    final target = Uint8List.fromList(
        List<int>.generate(1200, (_) => source.nextInt(256)));
    final plain = BytesBuilder()
      ..addByte(0x00)
      ..add([target.length & 0xFF, (target.length >> 8) & 0xFF])
      ..add(target);
    final block = _streamBlockForTest(plain.takeBytes());
    final frames =
        wireOpsFor([block], literalChunk: otaLiteralChunkForBinaryReq()).frames;
    expect(frames.length, greaterThan(4));
    final total = WireOps(frames).uniqueLiteralBytes;
    expect(total, block.originalLength);
    harness.wire(base: Uint8List(0), target: target);
    harness.link.binaryRequestHandler = (contact, reqData, tag) async {
      if (reqData.length < 2 || reqData[0] != reqTypeOta) return;
      final flen = reqData[1];
      if (reqData.length < 2 + flen) return;
      for (final response in harness.node
          .handlePacket(Uint8List.fromList(reqData.sublist(2, 2 + flen)))) {
        harness.link.simulatePush(binaryResponsePush(contact, tag, response));
      }
    };
    harness.node.arm(
        size: target.length, sha256: _sha256Bytes(target), token: 0xBADC0FFE);
    harness.node.handlePacket(buildStart(
        size: target.length,
        sha256: _sha256Bytes(target),
        targetId: _testTargetId,
        token: 0xBADC0FFE));
    for (final frame in frames.take(2)) {
      harness.node.handlePacket(frame);
    }
    harness.node.handlePacket(buildOp(otaOpAsk));
    final resumeAt = harness.node.nextExpected;
    expect(resumeAt, 3);

    final transfer = OtaTransfer(
      link: harness.link,
      contact: targetContact,
      contract: OtaStartContract(
        imageSize: target.length,
        imageSha256: _sha256Bytes(target),
        targetId: _testTargetId,
        token: 0,
      ),
      ops: const <DeltaOp>[],
      prebuiltOps: WireOps(frames),
      resumeFrom: resumeAt,
      windowSize: 2,
      askTimeout: const Duration(milliseconds: 200),
      maxRetriesPerWindow: 32,
      opSpacing: Duration.zero,
      askSettle: Duration.zero,
    );
    final progress = <TransferProgress>[];
    await transfer.run(onProgress: progress.add);

    expect(harness.node.stagedImage, target);
    expect(progress.every((p) => p.literalBytesTotal == total), isTrue);
    final initial = progress.first;
    expect(initial.opsApplied, 2);
    expect(initial.opsSent, 2);
    expect(initial.uniqueLiteralBytesSent, greaterThan(0));
    expect(initial.uniqueLiteralBytesSent, lessThan(total));
    for (var i = 1; i < progress.length; i++) {
      expect(progress[i].uniqueLiteralBytesSent!,
          greaterThanOrEqualTo(progress[i - 1].uniqueLiteralBytesSent!));
    }
    expect(progress.last.uniqueLiteralBytesSent, total);
    expect(progress.last.opsSent, progress.last.opsTotal);
  });

  test('deterministic packet loss still converges', () async {
    final harness = _Harness();
    final base = Uint8List.fromList(
        List<int>.generate(8192, (i) => (i * 13 + 5) & 0xFF));
    final target = _mutate(base, random);
    harness.wire(base: base, target: target, dropPercent: 12);
    final transfer =
        harness.makeTransfer(target: target, base: base, windowSize: 4);
    final result = await transfer.run();
    expect(harness.node.state, FakeNodeState.ready);
    expect(harness.node.stagedImage, target);
    expect(result.retries, greaterThan(0));
  });

  group('selective acks', () {
    Future<(TransferResult, _Harness)> lossy(
        {required bool sack, int window = 12, int drop = 30}) async {
      final harness = _Harness();
      final base = Uint8List.fromList(
          List<int>.generate(8192, (i) => (i * 13 + 5) & 0xFF));
      final target = _mutate(base, Random(0x5AC4));
      harness.wire(base: base, target: target, dropPercent: drop);
      harness.node.sackDepth = sack ? 16 : 0;
      final transfer = harness.makeTransfer(
          target: target, base: base, windowSize: window, selectiveAck: sack);
      final result = await transfer.run();
      expect(harness.node.state, FakeNodeState.ready);
      expect(harness.node.stagedImage, target);
      return (result, harness);
    }

    test('a lossy route finishes with selective acks', () async {
      final (gbn, _) = await lossy(sack: false);
      final (result, harness) = await lossy(sack: true);
      expect(harness.node.asksSack, greaterThan(0));
      expect(harness.node.asks, 0, reason: 'only OP_ASK_SACK is sent');
      expect(result.duplicateOps, greaterThan(0));
      expect(result.duplicateOps, lessThan(gbn.duplicateOps),
          reason: 'sack ${result.duplicateOps} vs go-back-N '
              '${gbn.duplicateOps} at 30% loss, window 12');
    });

    test('re-sends far less than go-back-N over the same loss', () async {
      // 20% and a window of 8: at the 30% the other cases use, go-back-N
      // with a window of 12 runs out of resend rounds and never finishes.
      final (gbn, _) = await lossy(sack: false, window: 8, drop: 20);
      final (sack, _) = await lossy(sack: true, window: 8, drop: 20);
      // Same frames, same loss pattern: go-back-N re-sends the rest of the
      // window behind every loss, selective acks only the losses.
      expect(sack.duplicateOps, lessThan(gbn.duplicateOps ~/ 2),
          reason: 'sack ${sack.duplicateOps} vs go-back-N ${gbn.duplicateOps}');
    });

    test('the window is capped at the reported hold depth', () async {
      final harness = _Harness();
      final base = Uint8List.fromList(
          List<int>.generate(8192, (i) => (i * 13 + 5) & 0xFF));
      final target = _mutate(base, Random(0x5AC4));
      harness.wire(base: base, target: target);
      harness.node.sackDepth = 8;
      final transfer = harness.makeTransfer(
          target: target, base: base, windowSize: 14, selectiveAck: true);
      final windows = <int?>[];
      await transfer.run(onProgress: (p) => windows.add(p.effectiveWindowSize));
      expect(harness.node.state, FakeNodeState.ready);
      // The first progress after a selective report already shows the cap.
      expect(windows.whereType<int>().first, lessThanOrEqualTo(8));
    });

    test('without the feature the node never answers, so it fails', () async {
      final harness = _Harness();
      final base =
          Uint8List.fromList(List<int>.generate(4096, (i) => i & 0xFF));
      final target = _mutate(base, Random(7));
      harness.wire(base: base, target: target);
      // sackDepth stays 0: a node without otaFeatSack drops OP_ASK_SACK.
      final transfer =
          harness.makeTransfer(target: target, base: base, selectiveAck: true);
      await expectLater(transfer.run(), throwsA(isA<OtaTransferException>()));
    });
  });

  group('the final window', () {
    Future<(OtaTransfer, _Harness)> setUp({required bool sack}) async {
      final harness = _Harness();
      final base =
          Uint8List.fromList(List<int>.generate(4096, (i) => (i * 7) & 0xFF));
      final target = _mutate(base, Random(11), edits: 20);
      harness.wire(base: base, target: target);
      harness.node.sackDepth = sack ? 16 : 0;
      return (
        harness.makeTransfer(target: target, base: base, selectiveAck: sack),
        harness
      );
    }

    // Older firmware never advances past OP_END. Waiting for it to would
    // re-send OP_END until the rounds ran out and fail a staged, verified
    // image.
    test('a node from before v1.18.0-dev.8 still finishes', () async {
      final (transfer, harness) = await setUp(sack: false);
      harness.node.legacyEnd = true;
      await transfer.run();
      expect(harness.node.state, FakeNodeState.ready);
    });

    // Current firmware without selective acks: a lost OP_END is re-sent too,
    // rather than the transfer ending with nothing verified.
    test('without selective acks a lost OP_END is still re-sent', () async {
      final (transfer, harness) = await setUp(sack: false);
      harness.node.loseFirstEnd = true;
      await transfer.run();
      expect(harness.node.endsSeen, greaterThan(1));
      expect(harness.node.state, FakeNodeState.ready);
    });

    // The legacy-firmware allowance must not fire after a couple of
    // losses: a current node that loses its first three OP_ENDs still
    // has to reach ready, not be reported finished while staging.
    test('repeatedly lost OP_END is not mistaken for legacy firmware',
        () async {
      final (transfer, harness) = await setUp(sack: false);
      harness.node.endsToLose = 3;
      await transfer.run();
      expect(harness.node.endsSeen, 4);
      expect(harness.node.state, FakeNodeState.ready);
    });

    // A node with selective acks is newer, and one still waiting for OP_END
    // after the last window has not finished: the lost OP_END is re-sent.
    test('with selective acks a lost OP_END is re-sent', () async {
      final (transfer, harness) = await setUp(sack: true);
      harness.node.loseFirstEnd = true;
      await transfer.run();
      expect(harness.node.endsSeen, greaterThan(1));
      expect(harness.node.state, FakeNodeState.ready);
    });
  });

  group('stream blocks', () {
    test('a stream block stages the exact image', () async {
      final harness = _Harness();
      final base = _patternImage(4096);
      final target = _mutate(base, Random(11), edits: 20);
      harness.wire(base: base, target: target);
      final plain = _tokenizeForTest(computeDelta(base, target).ops);
      expect(plain.length, lessThanOrEqualTo(otaStreamBlockMax));
      final transfer = harness.makeTransfer(
        target: target,
        base: base,
        customOps: [_streamBlockForTest(plain)],
      );
      await transfer.run();
      expect(harness.node.state, FakeNodeState.ready);
      expect(harness.node.stagedImage, target);
    });

    test('PATCH tokens overlay runs on the base slice', () async {
      final harness = _Harness();
      final base = _patternImage(4096);
      final target = Uint8List.fromList(base);
      target[1010] = 1;
      target[1011] = 2;
      target[1050] = 9;
      harness.wire(base: base, target: target);
      final b = BytesBuilder();
      void u16(int v) => b.add([v & 0xFF, (v >> 8) & 0xFF]);
      void u32(int v) => b
          .add([v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF, (v >> 24) & 0xFF]);
      // COPY 0..1000, PATCH base1000 len100 with runs {10:[1,2], 50:[9]},
      // COPY 1100..4096 (two tokens, one block if it fits: plain token
      // bytes are small even though the image is 4 KiB).
      b.addByte(0xFF);
      u32(0);
      u16(1000);
      b.addByte(0xFE);
      u32(1000);
      u16(100);
      b.addByte(2);
      u16(10);
      u16(2);
      b.add([1, 2]);
      u16(50);
      u16(1);
      b.add([9]);
      b.addByte(0xFF);
      u32(1100);
      u16(2996);
      final plain = b.takeBytes();
      final transfer = harness.makeTransfer(
        target: target,
        base: base,
        customOps: [_streamBlockForTest(plain)],
      );
      await transfer.run();
      expect(harness.node.state, FakeNodeState.ready);
      expect(harness.node.stagedImage, target);
    });

    test('stream blocks survive loss with selective acks', () async {
      final harness = _Harness();
      final base = _patternImage(4096);
      final target = _mutate(base, Random(23), edits: 40);
      harness.wire(base: base, target: target, dropPercent: 20);
      harness.node.sackDepth = 16;
      final plain = _tokenizeForTest(computeDelta(base, target).ops);
      final transfer = harness.makeTransfer(
        target: target,
        base: base,
        windowSize: 8,
        selectiveAck: true,
        customOps: [_streamBlockForTest(plain)],
      );
      await transfer.run();
      expect(harness.node.state, FakeNodeState.ready);
      expect(harness.node.stagedImage, target);
    });
  });

  test('wrong arm token: node stays idle and the transfer fails', () async {
    final harness = _Harness();
    final base = Uint8List.fromList(List<int>.generate(2048, (i) => i & 0xFF));
    final target = _mutate(base, random, edits: 10);
    harness.wire(base: base, target: target);
    harness.node.arm(
      size: target.length,
      sha256: _sha256Bytes(target),
      token: 0x11111111, // the arm the operator would actually approve
    );
    harness.link.binaryRequestHandler = (contact, reqData, tag) async {
      if (reqData.length >= 2 && reqData[0] == reqTypeOta) {
        final flen = reqData[1];
        if (reqData.length < 2 + flen) return;
        final frame = Uint8List.fromList(reqData.sublist(2, 2 + flen));
        for (final response in harness.node.handlePacket(frame)) {
          harness.link.simulatePush(binaryResponsePush(contact, tag, response));
        }
      }
    };
    final ops = computeDelta(base, target).ops;
    final transfer = OtaTransfer(
      link: harness.link,
      contact: targetContact,
      contract: OtaStartContract(
        imageSize: target.length,
        imageSha256: _sha256Bytes(target),
        targetId: _testTargetId,
        token: 0x22222222, // attacker's guess — not the pending arm's token
      ),
      ops: ops,
      windowSize: 4,
      askTimeout: const Duration(milliseconds: 50),
      maxRetriesPerWindow: 3,
      opSpacing: Duration.zero,
    );
    await expectLater(transfer.run, throwsA(isA<OtaTransferException>()));
    expect(harness.node.state, FakeNodeState.idle);
    expect(harness.node.err, 7);
  });

  test('parsePathList accepts a comma-separated 2-byte path', () {
    final route = OtaRoute.parsePathList('c0ff, c0c0');
    expect(route.encodedPathLen, 0x42);
    expect(route.path, [0xC0, 0xFF, 0xC0, 0xC0]);
    expect(route.manual, isTrue);
    expect(OtaRoute.parsePathList(' ').path, isEmpty);
    expect(() => OtaRoute.parsePathList('c0ff,00'),
        throwsA(isA<OtaTransferException>()));
    expect(() => OtaRoute.parsePathList('gg'),
        throwsA(isA<OtaTransferException>()));
  });

  test('parsePathList treats meshcli "0" as a manual zero hop', () {
    final route = OtaRoute.parsePathList('0');
    expect(route.path, isEmpty);
    expect(route.encodedPathLen, 0);
    expect(route.manual, isTrue);
  });

  test('fromContactPath keeps the contact path and encodes the length', () {
    final route = OtaRoute.fromContactPath(
      outPathLen: 0x02, // 2 hops, 1-byte hashes
      outPath: Uint8List.fromList([0xAA, 0xBB]),
    );
    expect(route.encodedPathLen, 0x02);
    expect(route.path, [0xAA, 0xBB]);
    expect(route.manual, isFalse);

    final two = OtaRoute.fromContactPath(
      outPathLen: 0x43, // 3 hops, 2-byte hashes
      outPath: Uint8List.fromList([1, 2, 3, 4, 5, 6]),
    );
    expect(two.path, [1, 2, 3, 4, 5, 6]);
    expect(two.encodedPathLen, 0x43);

    expect(
      () => OtaRoute.fromContactPath(outPathLen: 0xFF, outPath: Uint8List(0)),
      throwsA(isA<OtaTransferException>()),
    );
  });

  test('route parsing covers the remaining error branches', () {
    expect(
        () => OtaRoute.parsePathList('c0ff,aa'), // mixed hop sizes
        throwsA(isA<OtaTransferException>()));
    expect(
        () => OtaRoute.parsePathList('abc'), // odd length
        throwsA(isA<OtaTransferException>()));
    expect(() => OtaRoute.parsePathList('gg'),
        throwsA(isA<OtaTransferException>()));
    expect(
        () => OtaRoute.parsePathList('001122334455'), // 6-byte hop: too big
        throwsA(isA<OtaTransferException>()));
    expect(
        () => OtaRoute.parsePathList('c0ff,gg'), // bad char past the first hop
        throwsA(isA<OtaTransferException>()));
    final twoHops = List.filled(22, 'aabbcc').join(','); // 66 bytes of path
    expect(
        () => OtaRoute.parsePathList(twoHops), // exceeds MAX_PATH_SIZE
        throwsA(isA<OtaTransferException>()));
    final tooMany = List.filled(64, 'aa').join(','); // 64 hops
    expect(() => OtaRoute.parsePathList(tooMany),
        throwsA(isA<OtaTransferException>()));
    expect(OtaTransferException('why').toString(), 'OtaTransferException: why');
    expect(OtaContactLostException('why').toString(),
        'OtaContactLostException: why');
    expect(OtaContactLostException('why', cause: StateError('x')).toString(),
        'OtaContactLostException: why (Bad state: x)');
    expect(
      () => OtaRoute.fromContactPath(
          outPathLen: 0x42, outPath: Uint8List.fromList([0xAA])), // wants 4
      throwsA(isA<OtaTransferException>()),
    );
  });

  test('completeNextExpected counts every op frame', () {
    final ops = computeDelta(Uint8List(0), Uint8List.fromList([1, 2, 3])).ops;
    final wire = wireOpsFor(ops);
    expect(wire.completeNextExpected, wire.frames.length);
  });

  test('a node that acknowledges but never commits loses contact', () async {
    final harness = _Harness();
    final base = Uint8List(0);
    final target = Uint8List.fromList(List<int>.generate(24, (i) => i));
    harness.wire(base: base, target: target);
    harness.node.commitPerAsk = 0; // applies the ops, watermark never moves
    harness.link.binaryRequestHandler = (contact, reqData, tag) async {
      if (reqData.length >= 2 && reqData[0] == reqTypeOta) {
        final flen = reqData[1];
        if (reqData.length < 2 + flen) return;
        final frame = Uint8List.fromList(reqData.sublist(2, 2 + flen));
        for (final response in harness.node.handlePacket(frame)) {
          harness.link.simulatePush(binaryResponsePush(contact, tag, response));
        }
      }
    };
    harness.node.arm(
      size: target.length,
      sha256: _sha256Bytes(target),
      token: 0xBADC0FFE,
    );
    final transfer = OtaTransfer(
      link: harness.link,
      contact: targetContact,
      contract: OtaStartContract(
        imageSize: target.length,
        imageSha256: _sha256Bytes(target),
        targetId: _testTargetId,
        token: 0xBADC0FFE,
      ),
      ops: computeDelta(base, target).ops,
      windowSize: 2,
      askTimeout: const Duration(milliseconds: 50),
      maxRetriesPerWindow: 8,
      maxResendRounds: 2,
      opSpacing: Duration.zero,
      askSettle: Duration.zero,
    );
    // Exhausted re-send rounds are lost contact, not a definite failure:
    // the node keeps its staged bytes and the transfer can resume.
    final progress = <TransferProgress>[];
    await expectLater(
      transfer.run(onProgress: progress.add),
      throwsA(isA<OtaContactLostException>()
          .having((e) => e.message, 'message', contains('stalled'))),
    );
    // The re-sends this window spent before stalling are in the last
    // progress, so pausing on the throw saves them.
    expect(progress, isNotEmpty);
    expect(progress.last.duplicateOps, greaterThan(0));
    expect(progress.last.retries, greaterThan(0));
    // The ops (END included) reached the node: its staged slot was kept.
    expect(harness.node.state, FakeNodeState.ready);
  });

  test('asks that go unanswered past the retry limit lose contact', () async {
    final harness = _Harness();
    final base = Uint8List(0);
    final target = Uint8List.fromList(List<int>.generate(24, (i) => i));
    harness.wire(base: base, target: target);
    harness.node.arm(
      size: target.length,
      sha256: _sha256Bytes(target),
      token: 0xBADC0FFE,
    );
    var asksDropped = 0;
    harness.link.binaryRequestHandler = (contact, reqData, tag) async {
      if (reqData.length >= 2 && reqData[0] == reqTypeOta) {
        final flen = reqData[1];
        if (reqData.length < 2 + flen) return;
        final frame = Uint8List.fromList(reqData.sublist(2, 2 + flen));
        // The node takes the ops but its reports never come back.
        if (frame.length > 2 && frame[2] == otaOpAsk) asksDropped++;
        for (final response in harness.node.handlePacket(frame)) {
          if (frame.length > 2 && frame[2] == otaOpAsk) continue;
          harness.link.simulatePush(binaryResponsePush(contact, tag, response));
        }
      }
    };
    final transfer = OtaTransfer(
      link: harness.link,
      contact: targetContact,
      contract: OtaStartContract(
        imageSize: target.length,
        imageSha256: _sha256Bytes(target),
        targetId: _testTargetId,
        token: 0xBADC0FFE,
      ),
      ops: computeDelta(base, target).ops,
      windowSize: 2,
      askTimeout: const Duration(milliseconds: 20),
      maxRetriesPerWindow: 2,
      opSpacing: Duration.zero,
      askSettle: Duration.zero,
    );
    final progress = <TransferProgress>[];
    await expectLater(
      transfer.run(onProgress: progress.add),
      throwsA(isA<OtaContactLostException>()
          .having((e) => e.message, 'message', contains('no report'))),
    );
    // 1 initial ask + 2 retries, then the typed outcome: the staged
    // session on the node is untouched (nothing aborted it).
    expect(asksDropped, 3);
    // The failed asks are in the last progress, so pausing on the throw
    // saves them instead of the stale counts from before the window.
    expect(progress, isNotEmpty);
    expect(progress.last.failedAsks, asksDropped);
    expect(progress.last.retries, greaterThan(0));
    // The ops (END included) reached the node: its staged slot was kept.
    expect(harness.node.state, FakeNodeState.ready);
  });

  test('a link timeout while sending loses contact', () async {
    final harness = _Harness();
    final base = Uint8List(0);
    final target = Uint8List.fromList(List<int>.generate(24, (i) => i));
    harness.wire(base: base, target: target);
    harness.node.arm(
      size: target.length,
      sha256: _sha256Bytes(target),
      token: 0xBADC0FFE,
    );
    harness.link.rawTxError = const DeviceCommandError.timeout();
    final transfer = OtaTransfer(
      link: harness.link,
      contact: targetContact,
      contract: OtaStartContract(
        imageSize: target.length,
        imageSha256: _sha256Bytes(target),
        targetId: _testTargetId,
        token: 0xBADC0FFE,
      ),
      ops: computeDelta(base, target).ops,
      opSpacing: Duration.zero,
    );
    await expectLater(
      transfer.run(),
      throwsA(isA<OtaContactLostException>().having(
          (e) => e.cause,
          'cause',
          isA<DeviceCommandError>()
              .having((e) => e.kind, 'kind', DeviceCommandErrorKind.timeout))),
    );
  });

  test('a link disconnect mid-transfer loses contact', () async {
    final harness = _Harness();
    final base = Uint8List(0);
    final target = Uint8List.fromList(List<int>.generate(64, (i) => i));
    harness.wire(base: base, target: target);
    harness.node.arm(
      size: target.length,
      sha256: _sha256Bytes(target),
      token: 0xBADC0FFE,
    );
    var sent = 0;
    harness.link.binaryRequestHandler = (contact, reqData, tag) async {
      if (++sent > 2) {
        harness.link.rawTxError =
            const DeviceCommandError.disconnected(message: 'link dropped');
        return;
      }
      if (reqData.length >= 2 && reqData[0] == reqTypeOta) {
        final flen = reqData[1];
        if (reqData.length < 2 + flen) return;
        final frame = Uint8List.fromList(reqData.sublist(2, 2 + flen));
        for (final response in harness.node.handlePacket(frame)) {
          harness.link.simulatePush(binaryResponsePush(contact, tag, response));
        }
      }
    };
    final transfer = OtaTransfer(
      link: harness.link,
      contact: targetContact,
      contract: OtaStartContract(
        imageSize: target.length,
        imageSha256: _sha256Bytes(target),
        targetId: _testTargetId,
        token: 0xBADC0FFE,
      ),
      ops: computeDelta(base, target).ops,
      windowSize: 8,
      askTimeout: const Duration(milliseconds: 20),
      opSpacing: Duration.zero,
      askSettle: Duration.zero,
    );
    await expectLater(
      transfer.run(),
      throwsA(isA<OtaContactLostException>().having(
          (e) => e.cause,
          'cause',
          isA<DeviceCommandError>().having(
              (e) => e.kind, 'kind', DeviceCommandErrorKind.disconnected))),
    );
    // The node only ever saw the first sends; it keeps them staged.
    expect(harness.node.state, FakeNodeState.staging);
  });

  test('a definite device error while sending is not lost contact', () async {
    final harness = _Harness();
    final base = Uint8List(0);
    final target = Uint8List.fromList(List<int>.generate(24, (i) => i));
    harness.wire(base: base, target: target);
    harness.node.arm(
      size: target.length,
      sha256: _sha256Bytes(target),
      token: 0xBADC0FFE,
    );
    harness.link.rawTxError = const DeviceCommandError.device(3);
    final transfer = OtaTransfer(
      link: harness.link,
      contact: targetContact,
      contract: OtaStartContract(
        imageSize: target.length,
        imageSha256: _sha256Bytes(target),
        targetId: _testTargetId,
        token: 0xBADC0FFE,
      ),
      ops: computeDelta(base, target).ops,
      opSpacing: Duration.zero,
    );
    await expectLater(
      transfer.run(),
      throwsA(isA<DeviceCommandError>()
          .having((e) => e.kind, 'kind', DeviceCommandErrorKind.device)),
    );
  });

  test('cancellation stops the transfer between windows', () async {
    final harness = _Harness();
    final base = Uint8List.fromList(
        List<int>.generate(16384, (i) => (i * 7 + 1) & 0xFF));
    final target = _mutate(base, random, edits: 200);
    harness.wire(base: base, target: target);
    final transfer =
        harness.makeTransfer(target: target, base: base, windowSize: 2);
    var progressCalls = 0;
    await expectLater(
      transfer.run(onProgress: (_) {
        progressCalls++;
        if (progressCalls == 1) transfer.cancel();
      }),
      throwsA(isA<OtaTransferException>()),
    );
    expect(transfer.cancelRequested, isTrue);
  });

  test('a lagging node is waited for, not re-broadcast at', () async {
    final harness = _Harness();
    final base = Uint8List.fromList(
        List<int>.generate(8192, (i) => (i * 29 + 3) & 0xFF));
    final target = _mutate(base, random);
    harness.wire(base: base, target: target);
    final transfer = harness.makeTransfer(target: target, base: base);
    // The node takes the window off the air but commits one op per ask, as a
    // flash write that stalls the watermark does on hardware.
    harness.node.commitPerAsk = 1;
    final result = await transfer.run();
    expect(harness.node.state, FakeNodeState.ready);
    // Recovery came from asking again, so nothing was sent twice.
    expect(result.duplicateOps, 0,
        reason: 'a node that is merely behind must not be re-sent ops');
    expect(result.opAmplification, 1.0);
    expect(result.amplification, 1.0);
    expect(result.literalBytesSent, result.uniqueLiteralBytes);
  });

  test('the amplification metric counts re-broadcast bytes', () async {
    final harness = _Harness();
    // Own seed: the file shares one Random, which would make this case depend
    // on test order.
    final seeded = Random(0xA11CE);
    final base = Uint8List.fromList(
        List<int>.generate(4096, (i) => (i * 17 + 11) & 0xFF));
    final target = _mutate(base, seeded);
    harness.wire(base: base, target: target, dropPercent: 12);
    final transfer = harness.makeTransfer(target: target, base: base);
    final result = await transfer.run();
    expect(harness.node.state, FakeNodeState.ready);
    // Ops really were lost, so recovery had to re-broadcast: the metric must
    // show it rather than reporting a perfect 1.0x.
    expect(result.duplicateOps, greaterThan(0));
    expect(result.opAmplification, greaterThan(1.0));
  });

  test('result labels expose the efficiency numbers', () async {
    final harness = _Harness();
    final base = Uint8List.fromList(
        List<int>.generate(1024, (i) => (i * 13 + 5) & 0xFF));
    final target = _mutate(base, Random(0xBEEF));
    harness.wire(base: base, target: target);
    final transfer = harness.makeTransfer(target: target, base: base);
    final result = await transfer.run();
    // A clean link sends every byte once, and the labels say so.
    expect(result.amplification, 1.0);
    expect(result.amplificationLabel, '1.00x');
    expect(result.opAmplification, 1.0);
    expect(result.uniqueOps, transfer.wireOps.frames.length);
    expect(result.uniqueLiteralBytes, transfer.wireOps.uniqueLiteralBytes);
    expect(result.uniqueLiteralBytes, greaterThan(0));
  });

  test('a lost OP_START is sent again instead of losing contact', () async {
    final harness = _Harness();
    final target = Uint8List.fromList(
        List<int>.generate(4096, (i) => (i * 31 + 7) & 0xFF));
    harness.wire(base: Uint8List(0), target: target);
    // The first send is the START: lose it, and the node stays idle and
    // answers no ask until a START arrives.
    harness.link.dropPredicate = (n) => n == 1;
    final transfer = harness.makeTransfer(target: target, base: Uint8List(0));
    final result = await transfer.run();
    expect(harness.node.state, FakeNodeState.ready);
    expect(harness.node.stagedImage, target);
    expect(result.duplicateOps, greaterThan(0));
  });

  test('a START is not repeated once the node has answered', () async {
    final harness = _Harness();
    final target = Uint8List.fromList(
        List<int>.generate(4096, (i) => (i * 31 + 7) & 0xFF));
    harness.wire(base: Uint8List(0), target: target);
    final transfer = harness.makeTransfer(target: target, base: Uint8List(0));
    final result = await transfer.run();
    expect(harness.node.state, FakeNodeState.ready);
    expect(result.duplicateOps, 0);
  });

  test('a dropped link resumes from the node next_expected', () async {
    final harness = _Harness();
    final base = Uint8List.fromList(
        List<int>.generate(8192, (i) => (i * 23 + 9) & 0xFF));
    final target = _mutate(base, Random(0x5EED));
    harness.wire(base: base, target: target);
    harness.node.arm(
      size: target.length,
      sha256: _sha256Bytes(target),
      token: 0xBADC0FFE,
    );
    harness.link.binaryRequestHandler = (contact, reqData, tag) async {
      if (reqData.length >= 2 && reqData[0] == reqTypeOta) {
        final flen = reqData[1];
        if (reqData.length < 2 + flen) return;
        final frame = Uint8List.fromList(reqData.sublist(2, 2 + flen));
        for (final response in harness.node.handlePacket(frame)) {
          harness.link.simulatePush(binaryResponsePush(contact, tag, response));
        }
      }
    };

    // Drop the link after a couple of windows: the node keeps what it got.
    var sent = 0;
    final partial = OtaTransfer(
      link: harness.link,
      contact: targetContact,
      contract: OtaStartContract(
        imageSize: target.length,
        imageSha256: _sha256Bytes(target),
        targetId: _testTargetId,
        token: 0xBADC0FFE,
      ),
      ops: computeDelta(base, target).ops,
      windowSize: 2,
      askTimeout: const Duration(milliseconds: 200),
      maxRetriesPerWindow: 8,
      opSpacing: Duration.zero,
      askSettle: Duration.zero,
      shouldCancel: () => ++sent > 3,
    );
    var interrupted = false;
    try {
      await partial.run();
    } on OtaTransferException {
      interrupted = true;
    }
    expect(interrupted, isTrue);
    // The node commits on an ask, so ask once to learn where it actually is —
    // exactly what a reconnecting client must do.
    final staged = await _askOnce(harness);
    expect(staged, isNotNull);
    expect(staged!, greaterThan(1)); // the node kept the ops it applied

    // A resumed engine must not re-arm, and must finish from where it stopped.
    final resumed = OtaTransfer(
      link: harness.link,
      contact: targetContact,
      contract: OtaStartContract(
        imageSize: target.length,
        imageSha256: _sha256Bytes(target),
        targetId: _testTargetId,
        token: 0xBADC0FFE,
      ),
      ops: computeDelta(base, target).ops,
      windowSize: 2,
      askTimeout: const Duration(milliseconds: 200),
      maxRetriesPerWindow: 32,
      opSpacing: Duration.zero,
      askSettle: Duration.zero,
      resumeFrom: staged,
    );
    final result = await resumed.run();
    expect(harness.node.stagedImage, target);
    expect(result.uniqueOps, greaterThan(0));
    expect(result.amplification, 1.0);
    expect(result.opAmplification, 1.0);
    // The arm was consumed by the first attempt: nothing re-armed it.
    expect(harness.node.asks, greaterThan(0));
  });

  test('saved frames resume without arming or re-sending the prefix', () async {
    final harness = _Harness();
    final base = Uint8List.fromList(
        List<int>.generate(8192, (i) => (i * 31 + 7) & 0xFF));
    final target = _mutate(base, random);
    harness.wire(base: base, target: target);
    harness.link.binaryRequestHandler = (contact, reqData, tag) async {
      if (reqData.length < 2 || reqData[0] != reqTypeOta) return;
      final flen = reqData[1];
      if (reqData.length < 2 + flen) return;
      for (final response in harness.node
          .handlePacket(Uint8List.fromList(reqData.sublist(2, 2 + flen)))) {
        harness.link.simulatePush(binaryResponsePush(contact, tag, response));
      }
    };
    final frames = wireOpsFor(computeDelta(base, target).ops).frames;
    harness.node.arm(
        size: target.length, sha256: _sha256Bytes(target), token: 0xBADC0FFE);
    harness.node.handlePacket(buildStart(
        size: target.length,
        sha256: _sha256Bytes(target),
        targetId: _testTargetId,
        token: 0xBADC0FFE));
    for (final frame in frames.take(5)) {
      harness.node.handlePacket(frame);
    }
    // The fake commits received ops on an ask, like the real node.
    harness.node.handlePacket(buildOp(otaOpAsk));
    final resumeAt = harness.node.nextExpected;
    expect(resumeAt, 6);

    final transfer = OtaTransfer(
      link: harness.link,
      contact: targetContact,
      contract: OtaStartContract(
        imageSize: target.length,
        imageSha256: _sha256Bytes(target),
        targetId: _testTargetId,
        token: 0, // unused on resume: OP_START is not re-sent
      ),
      ops: const <DeltaOp>[],
      prebuiltOps: WireOps(frames),
      resumeFrom: resumeAt,
      windowSize: 4,
      askTimeout: const Duration(milliseconds: 200),
      maxRetriesPerWindow: 32,
      opSpacing: Duration.zero,
      askSettle: Duration.zero,
    );
    final progress = <TransferProgress>[];
    final result = await transfer.run(onProgress: progress.add);
    expect(harness.node.state, FakeNodeState.ready);
    expect(harness.node.stagedImage, target);
    expect(result.uniqueOps, frames.length);
    // Rate calculations must use only the ops sent in this run: the node's
    // watermark already includes the five ops from the interrupted session.
    final measured = progress.firstWhere((p) => p.opsApplied != null);
    expect(measured.opsThisRun, measured.opsApplied! - resumeAt + 1);
    expect(result.retries, 0);
    expect(result.duplicateOps, 0);
  });

  test('seeded re-send counters appear in progress and result on resume',
      () async {
    final harness = _Harness();
    final base = Uint8List.fromList(
        List<int>.generate(8192, (i) => (i * 31 + 7) & 0xFF));
    final target = _mutate(base, random);
    harness.wire(base: base, target: target);
    // Lose the reply to the first ask of the resumed run, so the run adds
    // one retry and one failed ask on top of the seeded counters.
    var dropFirstAskResponse = true;
    harness.link.binaryRequestHandler = (contact, reqData, tag) async {
      if (reqData.length < 2 || reqData[0] != reqTypeOta) return;
      final flen = reqData[1];
      if (reqData.length < 2 + flen) return;
      final frame = Uint8List.fromList(reqData.sublist(2, 2 + flen));
      if (dropFirstAskResponse && frame.length >= 3 && frame[2] == otaOpAsk) {
        dropFirstAskResponse = false;
        return;
      }
      for (final response in harness.node.handlePacket(frame)) {
        harness.link.simulatePush(binaryResponsePush(contact, tag, response));
      }
    };
    final frames = wireOpsFor(computeDelta(base, target).ops).frames;
    harness.node.arm(
        size: target.length, sha256: _sha256Bytes(target), token: 0xBADC0FFE);
    harness.node.handlePacket(buildStart(
        size: target.length,
        sha256: _sha256Bytes(target),
        targetId: _testTargetId,
        token: 0xBADC0FFE));
    for (final frame in frames.take(5)) {
      harness.node.handlePacket(frame);
    }
    harness.node.handlePacket(buildOp(otaOpAsk));
    final resumeAt = harness.node.nextExpected;

    final transfer = OtaTransfer(
      link: harness.link,
      contact: targetContact,
      contract: OtaStartContract(
        imageSize: target.length,
        imageSha256: _sha256Bytes(target),
        targetId: _testTargetId,
        token: 0,
      ),
      ops: const <DeltaOp>[],
      prebuiltOps: WireOps(frames),
      resumeFrom: resumeAt,
      cumulativeRetries: 7,
      cumulativeDuplicateOps: 5,
      cumulativeFailedAsks: 3,
      windowSize: 4,
      askTimeout: const Duration(milliseconds: 200),
      maxRetriesPerWindow: 32,
      opSpacing: Duration.zero,
      askSettle: Duration.zero,
    );
    final progress = <TransferProgress>[];
    final result = await transfer.run(onProgress: progress.add);
    expect(harness.node.stagedImage, target);
    final first = progress.firstWhere((p) => p.opsApplied != null);
    expect(first.retries, 7);
    expect(first.duplicateOps, 5);
    expect(first.failedAsks, 3);
    // The dropped ask reply adds one retry and one failed ask; no op is
    // re-broadcast, so the duplicate count stays at the seeded value.
    expect(result.retries, 8);
    expect(result.failedAsks, 4);
    expect(result.duplicateOps, 5);
  });

  test('every op frame fits a stock companion frame', () {
    final image = Uint8List.fromList(
        List<int>.generate(4096, (i) => (i * 31 + 7) & 0xFF));
    final transfer = OtaTransfer(
      link: FakeDeviceLink(snr: 6.0, rssi: -70),
      contact: targetContact,
      contract: OtaStartContract(
        imageSize: image.length,
        imageSha256: Uint8List(32),
        targetId: 1,
        token: 0x12345678,
      ),
      ops: computeDelta(Uint8List(0), image).ops,
    );
    for (final frame in transfer.wireOps.frames) {
      // command + pubkey(32) + REQ_TYPE_OTA + the op frame
      final companionFrame = 1 + 32 + 1 + frame.length;
      expect(companionFrame, lessThanOrEqualTo(otaStockCompanionFrameLimit),
          reason: 'op frame too large for a stock companion');
    }
    // The image still transfers whole: chunks cover every byte once.
    final literalBytes = transfer.wireOps.frames
        .where((f) => f[2] == otaOpLiteral)
        .fold<int>(0, (sum, f) => sum + (f[5] | (f[6] << 8)));
    expect(literalBytes, image.length);
  });

  test('compressed literals are chunked and count as their original bytes', () {
    final compressed = Uint8List.fromList(List<int>.generate(260, (i) => i));
    final wire = wireOpsFor([
      CompressedLiteralOp(compressed, 4096),
    ], literalChunk: otaLiteralChunkForBinaryReq());
    final frames = wire.frames;
    expect(frames.length, 4); // three 120/120/20-byte chunks plus OP_END
    expect(frames.first[2], otaOpLiteralZ);
    expect(frames.first[11] & otaLzStart, otaLzStart);
    expect(frames[2][11] & otaLzEnd, otaLzEnd);
    expect(wire.uniqueLiteralBytes, 4096);
    for (final frame in frames) {
      expect(1 + 32 + 1 + frame.length,
          lessThanOrEqualTo(otaStockCompanionFrameLimit));
    }
  });

  test('resume accounting counts a compressed stream once', () {
    final image = Uint8List.fromList(List<int>.filled(4096, 0x5A));
    final gz = GZipCodec(level: 9).encode(image);
    final raw = Uint8List.fromList(gz.sublist(10, gz.length - 8));
    final transfer = OtaTransfer(
      link: FakeDeviceLink(snr: 6, rssi: -70),
      contact: targetContact,
      contract: OtaStartContract(
        imageSize: image.length,
        imageSha256: _sha256Bytes(image),
        targetId: _testTargetId,
        token: 1,
      ),
      ops: [CompressedLiteralOp(raw, image.length)],
      resumeFrom: 2,
    );
    expect(transfer.literalBytesSent, image.length);
  });

  test('a compressed literal stream transfers end to end', () async {
    final image = Uint8List.fromList(List<int>.filled(4096, 0x5A));
    final h = _Harness()..wire(base: Uint8List(0), target: image);
    h.node.arm(
        size: image.length, sha256: _sha256Bytes(image), token: 0x12345678);
    h.link.binaryRequestHandler = (contact, reqData, tag) async {
      if (reqData.length >= 2 && reqData[0] == reqTypeOta) {
        final flen = reqData[1];
        if (reqData.length < 2 + flen) return;
        final frame = Uint8List.fromList(reqData.sublist(2, 2 + flen));
        for (final response in h.node.handlePacket(frame)) {
          h.link.simulatePush(binaryResponsePush(contact, tag, response));
        }
      }
    };
    final gz = GZipCodec(level: 9).encode(image);
    final raw = Uint8List.fromList(gz.sublist(10, gz.length - 8));
    final transfer = OtaTransfer(
      link: h.link,
      contact: targetContact,
      contract: OtaStartContract(
        imageSize: image.length,
        imageSha256: _sha256Bytes(image),
        targetId: _testTargetId,
        token: 0x12345678,
      ),
      ops: [CompressedLiteralOp(raw, image.length)],
      windowSize: 8,
      askTimeout: const Duration(milliseconds: 200),
      opSpacing: Duration.zero,
      askSettle: Duration.zero,
    );
    final result = await transfer.run();
    expect(h.node.state, FakeNodeState.ready);
    expect(h.node.stagedImage, image);
    expect(result.literalBytesSent, image.length);
  });

  // --- AIMD adaptation -----------------------------------------------------
  //
  // Each pattern runs twice with fresh scripted-loss counters: adaptive at
  // the policy window, and adaptation disabled pinned at the same window.
  // The headline metric is re-sends per KB of unique literal payload
  // (`TransferResult.resendsPerKb`), never the mixed `retries` counter.

  test('dropped OP_END is re-sent instead of ending the transfer', () async {
    final harness = _Harness();
    final target = _patternImage(4096);
    harness.wire(base: Uint8List(0), target: target);
    final seen = <int>{};
    // Lose the first transmission of the final frame (OP_END) only.
    harness.dropOutgoing = (frame) =>
        frame[2] != otaOpAsk && seen.add(_seqOf(frame)) && frame[2] == otaOpEnd;
    final transfer = harness.makeTransfer(
        target: target,
        base: Uint8List(0),
        windowSize: 4,
        askTimeout: const Duration(milliseconds: 30));
    final result = await transfer.run();
    expect(harness.node.state, FakeNodeState.ready);
    expect(harness.node.stagedImage, target);
    expect(result.duplicateOps, greaterThan(0));
  });

  test('AIMD: every Nth ask reply dropped shrinks then recovers', () async {
    Future<
        ({
          TransferResult result,
          List<TransferProgress> progress,
          List<String> logs
        })> run(bool adaptive) async {
      final harness = _Harness();
      final target = _patternImage(32768);
      harness.wire(base: Uint8List(0), target: target);
      var asks = 0;
      final seen = <int>{};
      harness.dropOutgoing = (frame) {
        if (frame[2] == otaOpAsk) return false;
        final seq = _seqOf(frame);
        return seq > 0 && seq % 19 == 0 && seq <= 95 && seen.add(seq);
      };
      harness.dropResponse = (frame) => ++asks % 3 == 0 && asks <= 45;
      final logs = <String>[];
      final transfer = harness.makeTransfer(
        target: target,
        base: Uint8List(0),
        windowSize: 8,
        adaptivePacing: adaptive,
        askTimeout: const Duration(milliseconds: 30),
        onLog: logs.add,
      );
      final progress = <TransferProgress>[];
      final result = await transfer.run(onProgress: progress.add);
      expect(harness.node.state, FakeNodeState.ready);
      expect(harness.node.stagedImage, target);
      return (result: result, progress: progress, logs: logs);
    }

    final adaptive = await run(true);
    final disabled = await run(false);
    final windows = [for (final p in adaptive.progress) p.effectiveWindowSize];
    expect(windows, contains(8));
    expect(windows.reduce((a, b) => a! < b! ? a : b), lessThan(8),
        reason: 'window must shrink under ask loss: $windows');
    expect(windows.last, 8,
        reason: 'window must recover to the policy ceiling: $windows');
    expect(adaptive.result.failedAsks, greaterThan(0));
    expect(disabled.progress.every((p) => p.effectiveWindowSize == 8), isTrue);
    expect(disabled.logs, isEmpty);
    expect(adaptive.result.resendsPerKb, lessThan(disabled.result.resendsPerKb),
        reason: 'adaptive ${adaptive.result.resendsPerKb}/KB '
            '(${adaptive.result.duplicateOps} dup) vs disabled '
            '${disabled.result.resendsPerKb}/KB '
            '(${disabled.result.duplicateOps} dup)');
  });

  test('AIMD: a burst outage of unanswered asks backs off to a 1-op window',
      () async {
    Future<
        ({
          TransferResult result,
          List<TransferProgress> progress,
          List<String> logs
        })> run(bool adaptive) async {
      final harness = _Harness();
      final target = _patternImage(32768);
      harness.wire(base: Uint8List(0), target: target);
      var asks = 0;
      final seen = <int>{};
      harness.dropOutgoing = (frame) {
        if (frame[2] == otaOpAsk) return false;
        final seq = _seqOf(frame);
        return seq > 0 && seq % 19 == 0 && seq <= 95 && seen.add(seq);
      };
      // 13 consecutive ask replies lost, then replies resume.
      harness.dropResponse = (frame) {
        asks++;
        return asks >= 8 && asks <= 20;
      };
      final logs = <String>[];
      final transfer = harness.makeTransfer(
        target: target,
        base: Uint8List(0),
        windowSize: 8,
        adaptivePacing: adaptive,
        askTimeout: const Duration(milliseconds: 30),
        onLog: logs.add,
      );
      final progress = <TransferProgress>[];
      final result = await transfer.run(onProgress: progress.add);
      expect(harness.node.state, FakeNodeState.ready);
      expect(harness.node.stagedImage, target);
      return (result: result, progress: progress, logs: logs);
    }

    final adaptive = await run(true);
    final disabled = await run(false);
    final windows = [for (final p in adaptive.progress) p.effectiveWindowSize];
    expect(windows, contains(1),
        reason: 'burst outage must back the window off fully: $windows');
    expect(windows.last, 8,
        reason: 'window must recover to the policy ceiling: $windows');
    expect(adaptive.result.failedAsks, greaterThanOrEqualTo(13));
    expect(adaptive.logs.any((l) => l.contains('window 8 -> 4')), isTrue,
        reason: 'shrink must be logged: ${adaptive.logs.take(3)}');
    expect(adaptive.result.resendsPerKb, lessThan(disabled.result.resendsPerKb),
        reason: 'adaptive ${adaptive.result.resendsPerKb}/KB '
            '(${adaptive.result.duplicateOps} dup) vs disabled '
            '${disabled.result.resendsPerKb}/KB '
            '(${disabled.result.duplicateOps} dup)');
  });

  test('AIMD: specific dropped ops shrink the window and cost fewer re-sends',
      () async {
    Future<
        ({
          TransferResult result,
          List<TransferProgress> progress,
          List<String> logs
        })> run(bool adaptive) async {
      final harness = _Harness();
      final target = _patternImage(32768);
      harness.wire(base: Uint8List(0), target: target);
      final seen = <int>{};
      const droppedSeqs = {17, 33, 49, 65, 81};
      harness.dropOutgoing = (frame) {
        if (frame[2] == otaOpAsk) return false;
        final seq = _seqOf(frame);
        return droppedSeqs.contains(seq) && seen.add(seq);
      };
      final logs = <String>[];
      final transfer = harness.makeTransfer(
        target: target,
        base: Uint8List(0),
        windowSize: 8,
        adaptivePacing: adaptive,
        askTimeout: const Duration(milliseconds: 30),
        onLog: logs.add,
      );
      final progress = <TransferProgress>[];
      final result = await transfer.run(onProgress: progress.add);
      expect(harness.node.state, FakeNodeState.ready);
      expect(harness.node.stagedImage, target);
      return (result: result, progress: progress, logs: logs);
    }

    final adaptive = await run(true);
    final disabled = await run(false);
    final windows = [for (final p in adaptive.progress) p.effectiveWindowSize];
    expect(windows.reduce((a, b) => a! < b! ? a : b), lessThan(8),
        reason: 'window must shrink on stalled windows: $windows');
    expect(windows.last, 8,
        reason: 'window must recover to the policy ceiling: $windows');
    expect(adaptive.result.failedAsks, 0);
    expect(adaptive.logs.any((l) => l.contains('window stalled')), isTrue,
        reason: 'stalled shrink must be logged: ${adaptive.logs.take(3)}');
    expect(adaptive.result.resendsPerKb, lessThan(disabled.result.resendsPerKb),
        reason: 'adaptive ${adaptive.result.resendsPerKb}/KB '
            '(${adaptive.result.duplicateOps} dup) vs disabled '
            '${disabled.result.resendsPerKb}/KB '
            '(${disabled.result.duplicateOps} dup)');
  });

  test('AIMD spacing widens under loss, caps at 4x, decays back on clean',
      () async {
    final harness = _Harness();
    final target = _patternImage(8192);
    harness.wire(base: Uint8List(0), target: target);
    var asks = 0;
    harness.dropResponse = (frame) => ++asks <= 6;
    final transfer = harness.makeTransfer(
      target: target,
      base: Uint8List(0),
      windowSize: 8,
      askTimeout: const Duration(milliseconds: 20),
      opSpacing: const Duration(milliseconds: 10),
    );
    final spacings = <Duration>[];
    await transfer.run(onProgress: (_) {
      spacings.add(transfer.effectiveOpSpacing);
    });
    expect(harness.node.state, FakeNodeState.ready);
    expect(spacings.reduce((a, b) => a > b ? a : b),
        const Duration(milliseconds: 40),
        reason: 'spacing must cap at 4x the 10ms policy spacing');
    expect(transfer.effectiveOpSpacing, const Duration(milliseconds: 10),
        reason: 'spacing must decay back to policy after clean windows');
    expect(transfer.effectiveWindowSize, 8);
  });

  test('AIMD spacing stays widened through the window after a stall', () async {
    final harness = _Harness();
    final target = _patternImage(8192);
    harness.wire(base: Uint8List(0), target: target);
    final seen = <int>{};
    harness.dropOutgoing = (frame) {
      if (frame[2] == otaOpAsk) return false;
      final seq = _seqOf(frame);
      return seq == 17 && seen.add(seq);
    };
    final transfer = harness.makeTransfer(
      target: target,
      base: Uint8List(0),
      windowSize: 8,
      askTimeout: const Duration(milliseconds: 30),
      opSpacing: const Duration(milliseconds: 10),
    );
    final spacings = <Duration>[];
    await transfer.run(onProgress: (_) {
      spacings.add(transfer.effectiveOpSpacing);
    });
    expect(harness.node.state, FakeNodeState.ready);
    final widenedAt =
        spacings.indexWhere((s) => s == const Duration(milliseconds: 15));
    expect(widenedAt, greaterThanOrEqualTo(0),
        reason: 'one stall widens spacing 1.5x: $spacings');
    expect(
        spacings[widenedAt + 1], greaterThan(const Duration(milliseconds: 10)),
        reason: 'spacing must not snap straight back to policy: $spacings');
    // The stall was at the policy window (8), so the ceiling is never
    // beaten and the widened spacing floor holds to the end.
    expect(spacings.last, const Duration(milliseconds: 15),
        reason: 'spacing must not decay below the stall floor: $spacings');
  });

  test('AIMD spacing floor sticks until the ceiling is beaten', () async {
    final harness = _Harness();
    final target = _patternImage(16384);
    harness.wire(base: Uint8List(0), target: target);
    final seen = <int>{};
    harness.dropOutgoing = (frame) {
      if (frame[2] == otaOpAsk) return false;
      final seq = _seqOf(frame);
      return seq == 17 && seen.add(seq);
    };
    final transfer = harness.makeTransfer(
      target: target,
      base: Uint8List(0),
      windowSize: 12,
      askTimeout: const Duration(milliseconds: 30),
      opSpacing: const Duration(milliseconds: 10),
    );
    final spacings = <Duration>[];
    await transfer.run(onProgress: (_) {
      spacings.add(transfer.effectiveOpSpacing);
    });

    expect(harness.node.state, FakeNodeState.ready);
    // seq 17 stalls the second window at 12: spacing widens 10 -> 15 ms
    // and that becomes the floor. The window recovers to the policy
    // ceiling of 12 but never beats it, so the floor holds to the end.
    expect(spacings, contains(const Duration(milliseconds: 15)));
    expect(spacings.last, const Duration(milliseconds: 15),
        reason: 'spacing must not decay below the stall floor: $spacings');
    expect(transfer.effectiveWindowSize, 12);
  });

  test('AIMD: a stalled window becomes a ceiling probed gently', () async {
    Future<({TransferResult result, List<int> windows, List<String> logs})> run(
        bool adaptive) async {
      final harness = _Harness();
      final target = _patternImage(65536);
      harness.wire(base: Uint8List(0), target: target);
      final seen = <int>{};
      late OtaTransfer transfer;
      harness.dropOutgoing = (frame) {
        if (frame[2] == otaOpAsk) return false;
        final seq = _seqOf(frame);
        // The link only carries windows up to 8: a first transmission sent
        // at a larger window is lost (its resend gets through).
        return seq > 0 && transfer.effectiveWindowSize > 8 && seen.add(seq);
      };
      final logs = <String>[];
      transfer = harness.makeTransfer(
        target: target,
        base: Uint8List(0),
        windowSize: 12,
        askTimeout: const Duration(milliseconds: 30),
        adaptivePacing: adaptive,
        onLog: logs.add,
      );
      final progress = <TransferProgress>[];
      final result = await transfer.run(onProgress: progress.add);
      expect(harness.node.state, FakeNodeState.ready);
      expect(harness.node.stagedImage, target);
      return (
        result: result,
        windows: [
          for (final p in progress) p.effectiveWindowSize ?? transfer.windowSize
        ],
        logs: logs,
      );
    }

    final adaptive = await run(true);
    final disabled = await run(false);
    final stallLogs =
        adaptive.logs.where((l) => l.contains('window stalled')).toList();
    expect(stallLogs, isNotEmpty);
    expect(stallLogs.first, contains('ceiling'),
        reason: 'the stall that sets the ceiling is logged: $stallLogs');
    final firstShrink = adaptive.windows.indexWhere((w) => w < 12);
    expect(firstShrink, greaterThanOrEqualTo(0));
    final settled = adaptive.windows.sublist(firstShrink);
    expect(settled.reduce((a, b) => a > b ? a : b), lessThanOrEqualTo(10),
        reason: 'after the first stall the window settles below the '
            'opening ceiling instead of re-climbing to it: $settled');
    expect(adaptive.result.resendsPerKb, lessThan(disabled.result.resendsPerKb),
        reason: 'ceiling learning must cost fewer re-sends than a fixed '
            'window: ${adaptive.result.resendsPerKb}/KB vs '
            '${disabled.result.resendsPerKb}/KB');
  });

  test('AIMD: beating a stall ceiling does not restart the sprint', () async {
    // Field pattern (Mall Cop, fast direct preset): the link stalls at the
    // policy window, stalls again partway up the recovery climb (random
    // single-op loss), then one clean window above that lower stall used
    // to erase the ceiling entirely and sprint back to the policy window
    // in consecutive +1 steps, stalling there all over again. Probing
    // above the fast-recovery zone must stay gentle for the whole run:
    // increments there are separated by repeated windows, never a run of
    // three consecutive +1 progress events at window >= 11.
    final harness = _Harness();
    final target = _patternImage(65536);
    harness.wire(base: Uint8List(0), target: target);
    final seen = <int>{};
    late OtaTransfer transfer;
    harness.dropOutgoing = (frame) {
      if (frame[2] == otaOpAsk) return false;
      final seq = _seqOf(frame);
      if (!seen.add(seq)) return false;
      // Capacity loss above window 12, plus one single-op loss that
      // lands on the recovery climb (op 41 sits in a window of 10).
      if (transfer.effectiveWindowSize > 12) return true;
      return seq == 41;
    };
    transfer = harness.makeTransfer(
      target: target,
      base: Uint8List(0),
      windowSize: 16,
      askTimeout: const Duration(milliseconds: 30),
    );
    final windows = <int>[];
    await transfer.run(onProgress: (p) {
      windows.add(p.effectiveWindowSize ?? transfer.windowSize);
    });
    expect(harness.node.state, FakeNodeState.ready);
    expect(harness.node.stagedImage, target);
    for (var i = 0; i + 2 < windows.length; i++) {
      final w = windows[i];
      expect(
        !(w >= 11 && windows[i + 1] == w + 1 && windows[i + 2] == w + 2),
        isTrue,
        reason: 'window sprinted $w -> ${w + 1} -> ${w + 2} after beating '
            'a stall ceiling: $windows',
      );
    }
  });

  test('AIMD: sustained clean windows relax a low stall ceiling', () async {
    // A stall recorded at a lower window must not throttle growth for the
    // rest of the run once the link proves clean for a sustained stretch.
    final harness = _Harness();
    final target = _patternImage(131072);
    harness.wire(base: Uint8List(0), target: target);
    final seen = <int>{};
    var lossy = true;
    final logs = <String>[];
    late OtaTransfer transfer;
    harness.dropOutgoing = (frame) {
      if (frame[2] == otaOpAsk) return false;
      final seq = _seqOf(frame);
      if (!lossy) return false;
      if (transfer.effectiveWindowSize > 12) return true;
      return seq == 41 && seen.add(seq);
    };
    transfer = harness.makeTransfer(
      target: target,
      base: Uint8List(0),
      windowSize: 16,
      askTimeout: const Duration(milliseconds: 30),
      onLog: (line) {
        logs.add(line);
        // Once the window stalls at 13 (the second, lower ceiling), restore
        // a clean link so the recovery can be observed to its end.
        if (line.contains('ceiling 13')) lossy = false;
      },
    );
    await transfer.run();
    expect(harness.node.state, FakeNodeState.ready);
    expect(harness.node.stagedImage, target);
    expect(
      logs.any((l) => l.contains('ceiling relaxed after sustained clean')),
      isTrue,
      reason: 'a ceiling must relax after sustained clean windows: $logs',
    );
    expect(transfer.effectiveWindowSize, 16,
        reason: 'growth must resume to the policy window after the ceiling '
            'relaxes');
  });

  test('slow timing opens at a small window, fast at full', () {
    final target = _patternImage(4096);
    final slowHarness = _Harness();
    slowHarness.wire(base: Uint8List(0), target: target);
    final slowTransfer = slowHarness.makeTransfer(
      target: target,
      base: Uint8List(0),
      windowSize: 14,
      timing: RouteTimingPolicy(
        radioParams: const RadioParams(
          frequencyHz: 926000000,
          bandwidthHz: 62500,
          spreadingFactor: 8,
          codingRate: 5,
        ),
        hops: 1,
      ),
    );
    expect(slowTransfer.effectiveWindowSize, 4,
        reason: 'a slow 1-hop link must not open at the policy ceiling');

    final fastHarness = _Harness();
    fastHarness.wire(base: Uint8List(0), target: target);
    final fastTransfer = fastHarness.makeTransfer(
      target: target,
      base: Uint8List(0),
      windowSize: 14,
      timing: RouteTimingPolicy(
        radioParams: const RadioParams(
          frequencyHz: 926000000,
          bandwidthHz: 500000,
          spreadingFactor: 7,
          codingRate: 5,
        ),
        hops: 0,
      ),
    );
    expect(fastTransfer.effectiveWindowSize, 14,
        reason: 'a fast zero-hop link keeps opening at the ceiling');

    final floodedHarness = _Harness();
    floodedHarness.wire(base: Uint8List(0), target: target);
    final floodedTransfer = floodedHarness.makeTransfer(
      target: target,
      base: Uint8List(0),
      windowSize: 14,
      timing: RouteTimingPolicy(
        radioParams: const RadioParams(
          frequencyHz: 926000000,
          bandwidthHz: 500000,
          spreadingFactor: 7,
          codingRate: 5,
        ),
        flooded: true,
      ),
    );
    expect(floodedTransfer.effectiveWindowSize, 4,
        reason: 'a flooded transfer opens small: the path length is unknown');
  });

  test('per-size spacing prices frames by their own airtime', () {
    final target = _patternImage(4096);
    final harness = _Harness();
    harness.wire(base: Uint8List(0), target: target);
    final timing = RouteTimingPolicy(
      radioParams: const RadioParams(
        frequencyHz: 926000000,
        bandwidthHz: 62500,
        spreadingFactor: 8,
        codingRate: 5,
      ),
      hops: 1,
      dutyCycle: 0.1,
    );
    final transfer = harness.makeTransfer(
      target: target,
      base: Uint8List(0),
      timing: timing,
      opSpacing: timing.opSpacing(payloadBytes: otaMaxPayload),
    );
    final ask = transfer.spacingAfterFrame(buildAsk());
    final copy = transfer
        .spacingAfterFrame(buildCopy(seq: 1, baseOffset: 0, length: 64));
    final literal = transfer
        .spacingAfterFrame(buildLiteralChunk(seq: 2, data: Uint8List(132)));
    // UK 10% duty floors: ASK raw23 ~2.1s, COPY raw39 ~2.9s, literal
    // raw167 ~9.6s. The old uniform spacing charged all three 10.5s.
    expect(ask, lessThan(copy));
    expect(copy, lessThan(literal));
    expect(copy.inMilliseconds, inInclusiveRange(2500, 3400));
    expect(literal.inMilliseconds, greaterThan(9000));
    expect(literal.inMilliseconds, lessThan(10500));
  });

  test('ask timeout rises above the slowest observed report RTT', () async {
    final target = _patternImage(4096);
    final harness = _Harness();
    harness.wire(base: Uint8List(0), target: target);
    final logs = <String>[];
    final transfer = harness.makeTransfer(
      target: target,
      base: Uint8List(0),
      askTimeout: const Duration(milliseconds: 120),
      onLog: logs.add,
    );
    // Every node answer lands ~100 ms late: inside the first timeout, but
    // slow enough that 1.5x the observed RTT must raise the floor.
    harness.link.binaryRequestHandler = (contact, reqData, tag) async {
      if (reqData.length < 2 || reqData[0] != reqTypeOta) return;
      final flen = reqData[1];
      if (reqData.length < 2 + flen) return;
      final frame = Uint8List.fromList(reqData.sublist(2, 2 + flen));
      final responses = harness.node.handlePacket(frame);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      for (final response in responses) {
        harness.link.simulatePush(binaryResponsePush(contact, tag, response));
      }
    };
    await transfer.run();
    expect(harness.node.state, FakeNodeState.ready);
    expect(transfer.effectiveAskTimeout,
        greaterThan(const Duration(milliseconds: 120)));
    expect(logs.any((l) => l.contains('ask timeout')), isTrue,
        reason: 'the raise is logged once, when it first bites');
  });

  test('patient re-asks are neutral: no shrink, no grow, no re-send', () async {
    final harness = _Harness();
    final base = _patternImage(8192);
    final target = _mutate(base, Random(0x9E57));
    harness.wire(base: base, target: target);
    final logs = <String>[];
    final transfer = harness.makeTransfer(
        target: target,
        base: base,
        windowSize: 4,
        askTimeout: const Duration(milliseconds: 30),
        onLog: logs.add);
    harness.node.commitPerAsk = 1;
    final progress = <TransferProgress>[];
    final result = await transfer.run(onProgress: progress.add);
    expect(harness.node.state, FakeNodeState.ready);
    expect(result.duplicateOps, 0);
    expect(progress.every((p) => p.effectiveWindowSize == 4), isTrue,
        reason: 'a lagging node must not shrink or grow the window');
    expect(logs, isEmpty);
  });

  test('ask backoff spaces repeated unanswered asks further apart', () async {
    final harness = _Harness();
    final target = _patternImage(2048);
    harness.wire(base: Uint8List(0), target: target);
    final askTimes = <DateTime>[];
    harness.dropOutgoing = (frame) {
      if (frame[2] == otaOpAsk) askTimes.add(DateTime.now());
      return false;
    };
    var asks = 0;
    harness.dropResponse = (frame) => ++asks <= 3;
    final transfer = harness.makeTransfer(
      target: target,
      base: Uint8List(0),
      windowSize: 8,
      askTimeout: const Duration(milliseconds: 30),
      opSpacing: const Duration(milliseconds: 50),
    );
    await transfer.run();
    expect(harness.node.state, FakeNodeState.ready);
    expect(askTimes.length, greaterThanOrEqualTo(4));
    final gaps = [
      for (var i = 1; i < 4; i++) askTimes[i].difference(askTimes[i - 1])
    ];
    expect(gaps[1], greaterThan(gaps[0]),
        reason: 'backoff must grow between failures: $gaps');
    // gaps[1] also carries the re-sent START (sent after the second
    // unanswered ask, before the node has ever answered), so growth is
    // asserted against gaps[0] again rather than against gaps[1].
    expect(gaps[2], greaterThan(gaps[0]),
        reason: 'backoff must keep growing (capped): $gaps');
  });

  test('cancellation during ask backoff stops promptly', () async {
    final harness = _Harness();
    final target = _patternImage(2048);
    harness.wire(base: Uint8List(0), target: target);
    final firstAsk = Completer<void>();
    var asks = 0;
    harness.dropResponse = (frame) {
      asks++;
      if (!firstAsk.isCompleted) firstAsk.complete();
      return true; // every reply lost: the sender sits in ask backoff
    };
    final transfer = harness.makeTransfer(
      target: target,
      base: Uint8List(0),
      windowSize: 8,
      askTimeout: const Duration(milliseconds: 30),
      opSpacing: const Duration(milliseconds: 200),
    );
    final run = transfer.run();
    final expectation = expectLater(
      run,
      throwsA(isA<OtaTransferException>()
          .having((e) => e.message, 'message', 'cancelled')),
    );
    await firstAsk.future;
    // Policy spacing 200ms: the ask send itself is paced, the reply wait is
    // 30ms, then backoff (~600ms after widening) starts. Cancel inside it.
    await Future<void>.delayed(const Duration(milliseconds: 400));
    final stopwatch = Stopwatch()..start();
    transfer.cancel();
    await expectation;
    expect(stopwatch.elapsed, lessThan(const Duration(milliseconds: 300)),
        reason: 'cancel must interrupt ask backoff, not sleep through it');
    expect(asks, greaterThan(0));
  });

  test('resendsPerKb is duplicates per KiB of unique literal payload', () {
    final zero = TransferResult(
      packetsSent: 1,
      retries: 0,
      failedAsks: 0,
      elapsed: Duration.zero,
      uniqueOps: 1,
      duplicateOps: 3,
      literalBytesSent: 0,
      uniqueLiteralBytes: 0,
    );
    expect(zero.resendsPerKb, 0);
    final some = TransferResult(
      packetsSent: 9,
      retries: 4,
      failedAsks: 2,
      elapsed: Duration.zero,
      uniqueOps: 8,
      duplicateOps: 4,
      literalBytesSent: 4096,
      uniqueLiteralBytes: 2048,
    );
    expect(some.resendsPerKb, 2.0);
    expect(some.failedAsks, 2);
  });

  test('clean link: window stays at policy and nothing is re-sent', () async {
    final harness = _Harness();
    final target = _patternImage(8192);
    harness.wire(base: Uint8List(0), target: target);
    final transfer =
        harness.makeTransfer(target: target, base: Uint8List(0), windowSize: 8);
    final progress = <TransferProgress>[];
    final result = await transfer.run(onProgress: progress.add);
    expect(harness.node.state, FakeNodeState.ready);
    expect(result.duplicateOps, 0);
    expect(result.failedAsks, 0);
    expect(result.resendsPerKb, 0);
    expect(transfer.effectiveWindowSize, 8);
    expect(progress.every((p) => p.effectiveWindowSize == 8), isTrue);
  });
}
