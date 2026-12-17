// UK live-mesh efficiency soak (temporary bench tool, not shipped).
//
// Stages a real image on the target, transfers for a fixed wall-time (or op
// count), cancels, reads the node's staged offset (= unique image bytes
// landed), then aborts. Prints one RESULT {...} JSON line.
//
//   dart run bench/bin/uk_soak.dart --contact 3d3bc06e \
//     --env Xiao_S3_WIO_repeater_observer --mode local \
//     --image target.bin --base base.bin --seconds 900 --path fd \
//     --label baseline-local
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:companion_client/companion_client.dart';
import 'package:crypto/crypto.dart';
import 'package:device_link/device_link.dart';
import 'package:mesh_protocol/mesh_protocol.dart';
import 'package:ota_core/ota_core.dart';

String getArg(Map<String, String> a, String k, [String d = '']) => a[k] ?? d;

String _hex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

Uint8List _sha(List<int> d) => Uint8List.fromList(sha256.convert(d).bytes);

/// Raw on-air packet size for an OTA frame sent as REQ data:
/// plaintext = tag(4) + req_type(1) + frame_len(1) + frame, zero-padded to a
/// 16-byte block; raw = padded + MAC(2) + dst_hash(1) + src_hash(1) +
/// header(2) + path bytes (1 per hop in this firmware configuration).
int rawSizeForFrame(int frameLen, int hops) {
  final plain = 4 + 2 + frameLen;
  final padded = ((plain + 15) ~/ 16) * 16;
  return padded + 2 + 1 + 1 + 2 + hops;
}

Uint8List rawDeflate(List<int> bytes) {
  if (bytes.isEmpty) return Uint8List(0);
  final gz = GZipCodec(level: 9).encode(bytes);
  return Uint8List.fromList(gz.sublist(10, gz.length - 8));
}

/// Replica of app compressLiteralRuns (minRun 2048) for baseline mode.
List<DeltaOp> compressRuns(List<DeltaOp> ops, {int minRun = 2048}) {
  final out = <DeltaOp>[];
  var run = <Uint8List>[];
  var runLen = 0;
  void flush() {
    if (run.isEmpty) return;
    final total = runLen;
    final orig = run;
    run = <Uint8List>[];
    runLen = 0;
    if (total < minRun) {
      out.addAll(orig.map(LiteralOp.new));
      return;
    }
    final flat = BytesBuilder(copy: false);
    for (final c in orig) {
      flat.add(c);
    }
    final bytes = flat.takeBytes();
    var at = 0;
    while (at < bytes.length) {
      final end = at + 65535 > bytes.length ? bytes.length : at + 65535;
      final piece = Uint8List.sublistView(bytes, at, end);
      final comp = rawDeflate(piece);
      if (comp.length + 16 < piece.length) {
        out.add(CompressedLiteralOp(comp, piece.length));
      } else {
        out.add(LiteralOp(piece));
      }
      at = end;
    }
  }

  for (final op in ops) {
    if (op is LiteralOp) {
      run.add(op.data);
      runLen += op.data.length;
    } else {
      flush();
      out.add(op);
    }
  }
  flush();
  return out;
}

/// Replica of app/lib/services/stream_planner.dart (bench cannot depend on
/// the Flutter app package). Keep in step by eye.
List<DeltaOp> planStreamReplica(List<DeltaOp> ops, {Uint8List? base}) {
  const tokLit = 0x00;
  const tokPatch = 0xFE;
  const tokCopy = 0xFF;
  final out = <DeltaOp>[];
  final block = BytesBuilder(copy: false);
  var blockLen = 0;
  void put16(int v) => block.add([v & 0xFF, (v >> 8) & 0xFF]);
  void put32(int v) => block
      .add([v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF, (v >> 24) & 0xFF]);
  void flushBlock() {
    if (block.isEmpty) return;
    final plain = block.takeBytes();
    out.add(StreamBlockOp(rawDeflate(plain), plain.length));
    blockLen = 0;
  }

  void ensureRoom(int tokenBytes) {
    if (blockLen > 0 && blockLen + tokenBytes > otaStreamBlockMax) {
      flushBlock();
    }
  }

  void emitCopy(int baseOffset, int length) {
    var off = baseOffset;
    var remaining = length;
    while (remaining > 0) {
      final take =
          remaining < otaStreamBlockMax - 7 ? remaining : otaStreamBlockMax - 7;
      ensureRoom(7);
      block.addByte(tokCopy);
      put32(off);
      put16(take);
      blockLen += 7;
      off += take;
      remaining -= take;
    }
  }

  void emitLit(Uint8List data) {
    if (data.isEmpty) return;
    var at = 0;
    while (at < data.length) {
      final room = otaStreamBlockMax - 3;
      final take = data.length - at < room ? data.length - at : room;
      ensureRoom(3 + take);
      block.addByte(tokLit);
      put16(take);
      block.add(Uint8List.sublistView(data, at, at + take));
      blockLen += 3 + take;
      at += take;
    }
  }

  bool emitPatch(Uint8List baseImg, Uint8List data, int shift, int outPos) {
    final baseOff = outPos + shift;
    if (baseOff < 0 ||
        baseOff + data.length > baseImg.length ||
        data.length > 0xFFFF) {
      return false;
    }
    final runs = <(int, int)>[];
    var i = 0;
    while (i < data.length) {
      if (baseImg[baseOff + i] == data[i]) {
        i++;
        continue;
      }
      var end = i + 1;
      var lastDiff = i;
      while (end < data.length) {
        if (baseImg[baseOff + end] != data[end]) {
          lastDiff = end;
          end++;
        } else {
          var gap = 0;
          while (end + gap < data.length &&
              baseImg[baseOff + end + gap] == data[end + gap] &&
              gap <= 4) {
            gap++;
          }
          if (end + gap < data.length && gap <= 4) {
            end += gap;
          } else {
            break;
          }
        }
      }
      runs.add((i, lastDiff - i + 1));
      i = lastDiff + 1;
    }
    if (runs.isEmpty) {
      emitCopy(baseOff, data.length);
      return true;
    }
    var patchBytes = 8;
    for (final (_, len) in runs) {
      if (len > otaStreamBlockMax - 12) return false;
      patchBytes += 4 + len;
    }
    if (patchBytes >= 3 + data.length) return false;
    var posCursor = 0;
    var runIndex = 0;
    while (runIndex < runs.length) {
      final (firstPos, _) = runs[runIndex];
      if (firstPos > posCursor) {
        emitCopy(baseOff + posCursor, firstPos - posCursor);
        posCursor = firstPos;
      }
      var tokenBytes = 8;
      var endIndex = runIndex;
      var tokenEnd = posCursor;
      while (endIndex < runs.length) {
        final (pos, len) = runs[endIndex];
        if (tokenBytes + 4 + len > otaStreamBlockMax) break;
        if (pos + len - posCursor > 0xFFFF) break;
        if (endIndex - runIndex >= 255) break;
        tokenBytes += 4 + len;
        tokenEnd = pos + len;
        endIndex++;
      }
      if (endIndex == runIndex) return false;
      ensureRoom(tokenBytes);
      block.addByte(tokPatch);
      put32(baseOff + posCursor);
      put16(tokenEnd - posCursor);
      block.addByte(endIndex - runIndex);
      for (var r = runIndex; r < endIndex; r++) {
        final (pos, len) = runs[r];
        put16(pos - posCursor);
        put16(len);
        block.add(Uint8List.sublistView(data, pos, pos + len));
      }
      blockLen += tokenBytes;
      posCursor = tokenEnd;
      runIndex = endIndex;
    }
    if (posCursor < data.length) {
      emitCopy(baseOff + posCursor, data.length - posCursor);
    }
    return true;
  }

  var outPos = 0;
  int? lastShift;
  for (final op in ops) {
    switch (op) {
      case CopyOp(:final baseOffset, :final length):
        emitCopy(baseOffset, length);
        lastShift = baseOffset - outPos;
        outPos += length;
      case LiteralOp(:final data):
        var patched = false;
        final shift = lastShift;
        if (base != null && shift != null) {
          patched = emitPatch(base, data, shift, outPos);
        }
        if (!patched) emitLit(data);
        lastShift = null;
        outPos += data.length;
      case CompressedLiteralOp():
        throw ArgumentError('stream planning takes uncompressed ops');
      case StreamBlockOp():
        throw ArgumentError('stream planning takes uncompressed ops');
    }
  }
  flushBlock();
  return out;
}

List<Map<String, dynamic>> opsToJson(List<DeltaOp> ops) => [
      for (final op in ops)
        switch (op) {
          CopyOp(:final baseOffset, :final length) => {
              't': 'c',
              'o': baseOffset,
              'l': length,
            },
          LiteralOp(:final data) => {'t': 'l', 'd': base64Encode(data)},
          CompressedLiteralOp() => throw StateError('no cache for LZ ops'),
          StreamBlockOp() => throw StateError('no cache for stream ops'),
        }
    ];

List<DeltaOp> opsFromJson(List<dynamic> j) => [
      for (final e in j)
        if (e['t'] == 'c')
          CopyOp(e['o'] as int, e['l'] as int)
        else
          LiteralOp(Uint8List.fromList(base64Decode(e['d'] as String)))
    ];

Future<void> main(List<String> argv) async {
  final args = <String, String>{};
  for (var i = 0; i < argv.length; i++) {
    if (argv[i].startsWith('--') &&
        i + 1 < argv.length &&
        !argv[i + 1].startsWith('--')) {
      args[argv[i].substring(2)] = argv[++i];
    } else if (argv[i].startsWith('--')) {
      args[argv[i].substring(2)] = 'true';
    }
  }
  final host = getArg(args, 'host', '192.168.1.165');
  final port = int.parse(getArg(args, 'port', '5000'));
  final password = getArg(args, 'password', 'password');
  final env = getArg(args, 'env', 'Xiao_S3_WIO_repeater_observer');
  final contactPrefix = getArg(args, 'contact', '3d3bc06e');
  final mode = getArg(args, 'mode', 'local'); // local|localz|remote
  final image = File(getArg(args, 'image')).readAsBytesSync();
  final basePath = getArg(args, 'base');
  final base = basePath.isEmpty ? null : File(basePath).readAsBytesSync();
  final seconds = int.parse(getArg(args, 'seconds', '900'));
  final maxOps = int.parse(getArg(args, 'max-ops', '0'));
  final routePath = getArg(args, 'path', 'fd');
  final label = getArg(args, 'label', mode);
  final litChunk = int.parse(getArg(args, 'lit-chunk', '0'));
  final cachePath = getArg(args, 'ops-cache');
  final adaptive = args['no-adapt'] == null;

  final link = TcpDeviceLink(host: host, port: port);
  await link.connect();
  final client = CompanionClient(link);
  await client.drainMessages();
  final contacts = (await client.listContacts()).contacts;
  Contact? target;
  for (final c in contacts) {
    if (c.publicKeyHex.toLowerCase().startsWith(contactPrefix.toLowerCase())) {
      target = c;
      break;
    }
  }
  if (target == null) throw StateError('contact $contactPrefix not found');
  final t = target;

  // Route override (1 hop via relay) before login traffic where possible.
  final route = OtaRoute.parsePathList(routePath);
  final hops =
      route.path.isEmpty ? 0 : PathUtils.getHashCount(route.encodedPathLen);
  await link.setContactPath(t,
      path: route.path, encodedPathLen: route.encodedPathLen);

  LoginResult? login;
  for (var i = 0; i < 3; i++) {
    try {
      login = await client.login(t, password);
      if (login.ok) break;
    } catch (_) {
      await Future<void>.delayed(const Duration(seconds: 3));
    }
  }
  if (login == null || !login.ok || !login.isAdmin) {
    throw StateError('login failed');
  }
  Future<String> cli(String c) async => (await client.remoteCli(t, c)).trim();

  final radio = await link.radioParams();
  final tuning = await link.tuningParams();
  final duty = pacingDutyCycle(tuning);
  stdout.writeln('radio ${radio.frequencyHz / 1e6}MHz BW${radio.bandwidthHz} '
      'SF${radio.spreadingFactor} CR${radio.codingRate} '
      'companionDuty=${(duty * 100).toStringAsFixed(1)}% hops=$hops');
  final timing =
      RouteTimingPolicy(radioParams: radio, hops: hops, dutyCycle: duty);
  stdout.writeln('node radio: ${await cli('get radio')}');
  stdout.writeln('node dutycycle: ${await cli('get dutycycle')}');

  final nodeInfo = await queryNodeInfo(link, t,
      timeout: const Duration(seconds: 15), timing: timing);
  stdout.writeln(
      'nodeInfo: ${nodeInfo == null ? 'null' : 'ver=${nodeInfo.runningVersion} '
          'sha=${_hex(nodeInfo.runningSha256).substring(0, 16)} features=0x${nodeInfo.features.toRadixString(16)} '
          'maxLit=${nodeInfo.maxLiteral} slot=${nodeInfo.slotSize}'}');

  // ---- plan ----
  final tPlan0 = DateTime.now();
  List<DeltaOp> ops;
  var compareQueries = 0;
  if (cachePath.isNotEmpty && File(cachePath).existsSync()) {
    ops = opsFromJson(jsonDecode(File(cachePath).readAsStringSync()) as List);
    stdout.writeln('plan: loaded ${ops.length} ops from cache $cachePath');
  } else if (mode == 'remote') {
    final bh = BlockHashClient(
        link: link,
        contact: t,
        timeout: const Duration(seconds: 10),
        retries: 8,
        timing: timing);
    final res = await computeRemoteDiff(
      client: bh,
      image: image,
      onProgress: (p) {
        if (p.queries % 20 == 0) {
          stdout.writeln(
              '  compare queries=${p.queries} reused=${p.bytesReused} send=${p.bytesToSend}');
        }
      },
    );
    compareQueries = res.queries;
    stdout.writeln(
        'remote: queries=${res.queries} literal=${res.literalBytes} copy=${res.copyBytes} upToDate=${res.upToDate}');
    ops = res.ops;
    if (cachePath.isNotEmpty) {
      File(cachePath).writeAsStringSync(jsonEncode(opsToJson(ops)));
      stdout.writeln('plan: cached ops to $cachePath');
    }
  } else {
    if (base == null) throw StateError('--base required for local modes');
    final plannedMode = mode.startsWith('planned') || mode.startsWith('stream');
    final d =
        plannedMode ? planLocalDelta(base, image) : computeDelta(base, image);
    stdout.writeln(
        '${plannedMode ? 'planned' : 'local'}: ops=${d.opCount} literal=${d.literalBytes} copy=${d.copyBytes}');
    ops = d.ops;
  }
  if (mode == 'localz') ops = compressRuns(ops);
  if (mode == 'plannedz') ops = compressRuns(ops, minRun: 128);
  if (mode == 'stream') ops = planStreamReplica(ops);
  if (mode == 'stream7') ops = planStreamReplica(ops, base: base);
  if (args['compress'] == 'true' && mode == 'remote') {
    // remote+z handled by caller via mode localz only; kept explicit
  }
  final planSecs = DateTime.now().difference(tPlan0).inMilliseconds / 1000;

  final chunk = litChunk > 0 ? litChunk : otaLiteralChunkForBinaryReq();
  final lzChunk = int.parse(getArg(args, 'lz-chunk', '120'));
  final wire = wireOpsFor(ops, literalChunk: chunk, lzMaxData: lzChunk);
  var estAirMicros = 0;
  var estAirBottleneckMicros = 0;
  final rawHist = <String, int>{};
  for (final f in wire.frames) {
    final raw = rawSizeForFrame(f.length, hops);
    rawHist['$raw'] = (rawHist['$raw'] ?? 0) + 1;
    final air = loraTimeOnAirMicros(
        payloadBytes: raw,
        spreadingFactor: radio.spreadingFactor,
        bandwidthHz: radio.bandwidthHz,
        codingRate: radio.codingRate);
    estAirBottleneckMicros += air; // each device TXes each packet once
    estAirMicros += air * (1 + hops); // all traversals (companion+relays)
  }
  final uniqueLit = wire.uniqueLiteralBytes;
  stdout.writeln('wire: frames=${wire.frames.length} uniqueLit=$uniqueLit '
      'chunk=$chunk rawHist=$rawHist');
  stdout.writeln(
      'est full-transfer: bottleneckTX=${(estAirBottleneckMicros / 1e6).toStringAsFixed(1)}s '
      'allTX=${(estAirMicros / 1e6).toStringAsFixed(1)}s '
      'at10%=${(estAirBottleneckMicros / 1e6 / duty).round()}s');

  // LOG_RX raw length capture (reply-side audit)
  final rxRawHist = <int, int>{};
  final rxSub = link.pushes.listen((frame) {
    if (frame.length > 3 && frame[0] == 0x88) {
      final rawLen = frame.length - 3;
      rxRawHist[rawLen] = (rxRawHist[rawLen] ?? 0) + 1;
    }
  });

  // ---- stage ----
  final shaHex = _hex(_sha(image));
  final ver = 'uk-$label-${shaHex.substring(0, 6)}';
  final stageReply = await cli('ota stage ${image.length} $shaHex $ver');
  final arm = parseStageReply(stageReply);
  if (arm == null) throw StateError('stage refused: $stageReply');
  stdout.writeln('armed token=${arm.token.toRadixString(16)}');

  // ---- transfer (soak) ----
  final sw = Stopwatch()..start();
  var lastApplied = 0;
  final engine = OtaTransfer(
    link: link,
    contact: t,
    contract: OtaStartContract(
      imageSize: image.length,
      imageSha256: _sha(image),
      targetId: targetIdForEnvironment(env),
      token: arm.token,
    ),
    ops: ops,
    prebuiltOps: wire,
    // --flat-spacing pins the legacy uniform spacing (no timing policy),
    // isolating planner/chunk effects from per-size pacing.
    timing: args['flat-spacing'] == 'true' ? null : timing,
    opSpacing: args['flat-spacing'] == 'true'
        ? timing.opSpacing(payloadBytes: otaMaxPayload)
        : null,
    askTimeout: args['flat-spacing'] == 'true'
        ? timing.responseTimeout(
            requestBytes: 32,
            responseBytes: 48,
            floor: const Duration(seconds: 10))
        : null,
    askSettle: args['flat-spacing'] == 'true' ? timing.askSettle : null,
    windowSize: args['flat-spacing'] == 'true'
        ? timing.windowSizeFor(payloadBytes: otaMaxPayload)
        : null,
    adaptivePacing: adaptive,
    selectiveAck: args['sack'] == 'true',
    onLog: (s) => stdout.writeln('  $s'),
    shouldCancel: () =>
        sw.elapsed.inSeconds >= seconds ||
        (maxOps > 0 && lastApplied >= maxOps),
  );
  stdout.writeln(
      'engine window=${engine.windowSize} spacing=${engine.opSpacing.inMilliseconds}ms '
      'askTimeout=${engine.askTimeout.inMilliseconds}ms askSettle=${engine.askSettle.inMilliseconds}ms maxReasks=${engine.maxReasks}');
  try {
    await engine.run(onProgress: (p) {
      if (p.opsApplied != null) lastApplied = p.opsApplied!;
    });
    stdout.writeln('transfer COMPLETED (not cancelled)');
  } catch (e) {
    stdout.writeln('transfer ended: $e');
  }
  final wallSecs = sw.elapsed.inMilliseconds / 1000;
  await rxSub.cancel();

  // ---- read back node state, abort, idle check ----
  await Future<void>.delayed(const Duration(seconds: 3));
  final st = OtaStatus.parse(await cli('ota status'));
  stdout.writeln(
      'status after: state=${st?.state.name} off=${st?.offset}/${st?.size} err=${st?.err}');
  final abortReply = await cli('ota abort');
  stdout.writeln('abort: $abortReply');
  final st2 = OtaStatus.parse(await cli('ota status'));
  stdout.writeln(
      'status after abort: state=${st2?.state.name} off=${st2?.offset}');

  final landed = st?.offset ?? 0;
  final result = {
    'label': label,
    'mode': mode,
    'imageSize': image.length,
    'imageSha16': shaHex.substring(0, 16),
    'hops': hops,
    'duty': duty,
    'radio':
        '${radio.frequencyHz / 1e6}/${radio.bandwidthHz}/SF${radio.spreadingFactor}/CR${radio.codingRate}',
    'planSecs': planSecs,
    'compareQueries': compareQueries,
    'planOps': ops.length,
    'wireFrames': wire.frames.length,
    'uniqueLiteralBytes': uniqueLit,
    'chunk': chunk,
    'estBottleneckTXs': estAirBottleneckMicros / 1e6,
    'estAllTXs': estAirMicros / 1e6,
    'adaptive': adaptive,
    'window': engine.windowSize,
    'spacingMs': engine.opSpacing.inMilliseconds,
    'soakWallSecs': wallSecs,
    'packetsSent': engine.packetsSent,
    'retries': engine.retries,
    'failedAsks': engine.failedAsks,
    'literalBytesSent': engine.literalBytesSent,
    'opsAppliedAtCancel': lastApplied,
    'nodeOffsetLanded': landed,
    'landedPerHour': wallSecs > 0 ? landed * 3600 / wallSecs : 0,
    'rxRawHist': rxRawHist.map((k, v) => MapEntry('$k', v)),
  };
  stdout.writeln('RESULT ${jsonEncode(result)}');
  await link.disconnect();
  exit(0);
}
