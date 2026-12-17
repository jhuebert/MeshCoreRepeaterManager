import 'dart:async';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:ota_core/ota_core.dart';

/// LoRa OTA ops over WiFi HTTP. The repeater serves the same op frames the
/// LoRa path sends, one window per POST. All framing lives here so the
/// firmware shape and the app shape stay in one place.
class WifiOtaOpsException implements Exception {
  const WifiOtaOpsException(this.friendly, {this.statusCode});

  final String friendly;
  final int? statusCode;

  /// True when the endpoint is missing. Only the first failed contact before
  /// any op landed may fall back to the stock update page.
  bool get notFound => statusCode == 404;

  @override
  String toString() => 'WifiOtaOpsException: $friendly';
}

class WifiOtaOpsResult {
  const WifiOtaOpsResult({required this.nextExpected, required this.status});

  /// `next_expected` from the firmware ask after the window, or null when
  /// the node had no live session to report.
  final int? nextExpected;

  /// The `ota status` line from the same reply.
  final String status;
}

/// Derive the ops server base from the ElegantOTA page address. The page is
/// `http://<host>/update` on the default port and the ops server is on 8080
/// on the same host.
Uri wifiOpsBase(Uri elegantBase) {
  return Uri(scheme: elegantBase.scheme, host: elegantBase.host, port: 8080);
}

/// Encode one window as the batch the firmware expects: each frame as a
/// uint16 LE length prefix plus the frame bytes, hex encoded.
String encodeOpsBatch(List<Uint8List> frames) {
  final batch = <int>[];
  for (final frame in frames) {
    batch.add(frame.length & 0xFF);
    batch.add((frame.length >> 8) & 0xFF);
    batch.addAll(frame);
  }
  final sb = StringBuffer();
  for (final b in batch) {
    sb.write(b.toRadixString(16).padLeft(2, '0'));
  }
  return sb.toString();
}

/// The firmware's window caps (`WifiOtaOpsPolicy.h`): one POST carries at
/// most [wifiOpsMaxFrames] length-prefixed frames, and the decoded batch fits
/// [wifiOpsMaxBatchBytes] bytes, sent as at most [wifiOpsMaxHex] hex chars.
const wifiOpsMaxBatchBytes = 2048;
const wifiOpsMaxFrames = 16;
const wifiOpsMaxHex = 4096;

/// The window starting at [start]: whole frames only, up to the firmware's
/// batch, hex and frame-count caps. Returns at least one frame while [start]
/// is in range so a caller always makes progress (one literal frame is far
/// below the batch cap).
List<Uint8List> opsWindow(List<Uint8List> frames, int start) {
  if (start < 0 || start >= frames.length) return const [];
  var end = start;
  var bytes = 0;
  while (end < frames.length && end - start < wifiOpsMaxFrames) {
    final next = bytes + 2 + frames[end].length;
    if (next > wifiOpsMaxBatchBytes || next * 2 > wifiOpsMaxHex) break;
    bytes = next;
    end++;
  }
  return frames.sublist(start, end == start ? start + 1 : end);
}

/// Parse an ops reply: `next=<n>` first line, status line second.
WifiOtaOpsResult parseOpsReply(String body) {
  final lines = body.trim().split('\n');
  int? next;
  final first = lines.isEmpty ? '' : lines[0].trim();
  final match = RegExp(r'^next=(-?\d+)$').firstMatch(first);
  if (match != null) {
    final value = int.parse(match.group(1)!);
    next = value < 0 ? null : value;
  }
  final status = lines.length > 1 ? lines[1].trim() : '';
  return WifiOtaOpsResult(nextExpected: next, status: status);
}

final _stageLine =
    RegExp(r'^OK - staging armed \(size=(\d+)\) token=([0-9a-fA-F]{8})$');

/// Parse the stage success reply. Returns the token int or null.
int? parseStageToken(String reply) {
  final match = _stageLine.firstMatch(reply.trim());
  if (match == null) return null;
  return int.parse(match.group(2)!, radix: 16);
}

class WifiOtaOpsClient {
  WifiOtaOpsClient({
    http.Client? client,
    this.timeout = const Duration(seconds: 30),
  }) : _client = client ?? http.Client();

  final http.Client _client;
  final Duration timeout;

  Future<String> stage(
    Uri base, {
    required int size,
    required String shaHex,
    required String version,
  }) async {
    final uri = base.resolve('ota/stage');
    final http.Response response;
    try {
      response = await _client.post(
        uri,
        body: {'size': '$size', 'sha': shaHex, 'ver': version},
      ).timeout(timeout);
    } on http.ClientException catch (e) {
      throw WifiOtaOpsException('Could not reach WiFi OTA: ${e.message}');
    } on TimeoutException {
      throw WifiOtaOpsException('Could not reach WiFi OTA: timed out');
    }
    final body = response.body.trim();
    if (response.statusCode == 404) {
      throw WifiOtaOpsException('WiFi OTA not found', statusCode: 404);
    }
    if (response.statusCode != 200 || parseStageToken(body) == null) {
      throw WifiOtaOpsException(
        'Staging was refused (${response.statusCode}: '
        '${describeOtaError(OtaCliCommand.stage, body)})',
        statusCode: response.statusCode,
      );
    }
    return body;
  }

  Future<WifiOtaOpsResult> postOps(Uri base, List<Uint8List> frames) async {
    final uri = base.resolve('ota/ops');
    final hex = encodeOpsBatch(frames);
    final http.Response response;
    try {
      response = await _client.post(
        uri,
        body: {'ops': hex},
      ).timeout(timeout);
    } on http.ClientException catch (e) {
      throw WifiOtaOpsException('Could not reach WiFi OTA: ${e.message}');
    } on TimeoutException {
      throw WifiOtaOpsException('Could not reach WiFi OTA: timed out');
    }
    if (response.statusCode == 404) {
      throw WifiOtaOpsException('WiFi OTA not found', statusCode: 404);
    }
    if (response.statusCode != 200) {
      throw WifiOtaOpsException(
        'Ops were refused (${response.statusCode}: ${response.body.trim()})',
        statusCode: response.statusCode,
      );
    }
    return parseOpsReply(response.body);
  }

  Future<String> status(Uri base) async {
    final uri = base.resolve('ota/status');
    final http.Response response;
    try {
      response = await _client.get(uri).timeout(timeout);
    } on http.ClientException catch (e) {
      throw WifiOtaOpsException('Could not reach WiFi OTA: ${e.message}');
    } on TimeoutException {
      throw WifiOtaOpsException('Could not reach WiFi OTA: timed out');
    }
    if (response.statusCode == 404) {
      throw WifiOtaOpsException('WiFi OTA not found', statusCode: 404);
    }
    if (response.statusCode != 200) {
      throw WifiOtaOpsException(
        'Status was refused (${response.statusCode})',
        statusCode: response.statusCode,
      );
    }
    return response.body.trim();
  }

  Future<String> apply(Uri base) async {
    final uri = base.resolve('ota/apply');
    final http.Response response;
    try {
      response = await _client.post(uri).timeout(timeout);
    } on http.ClientException catch (e) {
      throw WifiOtaOpsException('Could not reach WiFi OTA: ${e.message}');
    } on TimeoutException {
      throw WifiOtaOpsException('Could not reach WiFi OTA: timed out');
    }
    if (response.statusCode == 404) {
      throw WifiOtaOpsException('WiFi OTA not found', statusCode: 404);
    }
    if (response.statusCode != 200) {
      final body = response.body.trim();
      throw WifiOtaOpsException(
        'Apply was refused (${response.statusCode}: '
        '${describeOtaError(OtaCliCommand.apply, body)})',
        statusCode: response.statusCode,
      );
    }
    return response.body.trim();
  }

  Future<String> abort(Uri base) async {
    final uri = base.resolve('ota/abort');
    final http.Response response;
    try {
      response = await _client.post(uri).timeout(timeout);
    } on http.ClientException catch (e) {
      throw WifiOtaOpsException('Could not reach WiFi OTA: ${e.message}');
    } on TimeoutException {
      throw WifiOtaOpsException('Could not reach WiFi OTA: timed out');
    }
    if (response.statusCode != 200) {
      throw WifiOtaOpsException(
        'Abort was refused (${response.statusCode})',
        statusCode: response.statusCode,
      );
    }
    return response.body.trim();
  }

  void close() => _client.close();
}
