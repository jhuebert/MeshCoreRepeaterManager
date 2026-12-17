import 'dart:async';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:ota_core/ota_core.dart' as ota;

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

class WifiOtaOpsResult extends ota.OtaOpsReply {
  const WifiOtaOpsResult({required super.nextExpected, required super.status});
}

/// Derive the ops server base from the ElegantOTA page address. The page is
/// `http://<host>/update` on the default port and the ops server is on 8080
/// on the same host.
Uri wifiOpsBase(Uri elegantBase) {
  return Uri(scheme: elegantBase.scheme, host: elegantBase.host, port: 8080);
}

/// Encode one window as the batch the firmware expects: each frame as a
/// uint16 LE length prefix plus the frame bytes, hex encoded.
String encodeOpsBatch(List<Uint8List> frames) =>
    ota.encodeHexBytes(ota.encodeOpsBatchBytes(frames));

/// The firmware's window caps (`OtaOpsPolicy.h`): one POST carries at most
/// [wifiOpsMaxFrames] length-prefixed frames, and the decoded batch fits
/// [wifiOpsMaxBatchBytes] bytes, sent as at most [wifiOpsMaxHex] hex chars.
const wifiOpsMaxBatchBytes = ota.otaOpsMaxBatchBytes;
const wifiOpsMaxFrames = ota.otaOpsMaxFrames;
const wifiOpsMaxHex = wifiOpsMaxBatchBytes * 2;

/// The window starting at [start]: whole frames only, up to the firmware's
/// batch, hex and frame-count caps. Returns at least one frame while [start]
/// is in range so a caller always makes progress (one literal frame is far
/// below the batch cap).
List<Uint8List> opsWindow(List<Uint8List> frames, int start) =>
    ota.otaOpsWindow(frames, start);

/// Parse an ops reply: `next=<n>` first line, status line second.
WifiOtaOpsResult parseOpsReply(String body) {
  final result = ota.parseOtaOpsReply(body);
  return WifiOtaOpsResult(
      nextExpected: result.nextExpected, status: result.status);
}

/// Parse the stage success reply. Returns the token int or null.
int? parseStageToken(String reply) => ota.parseStageReply(reply)?.token;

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
        '${ota.describeOtaError(ota.OtaCliCommand.stage, body)})',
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

  /// Send one raw read-only OTA query frame to the ops server and return the
  /// raw report frame. Old firmware without `/ota/query` answers 404.
  Future<Uint8List> query(Uri base, Uint8List frame) async {
    final uri = base.resolve('ota/query');
    final http.Response response;
    try {
      response = await _client.post(
        uri,
        body: {'frame': ota.encodeHexBytes(frame)},
      ).timeout(timeout);
    } on http.ClientException catch (e) {
      throw WifiOtaOpsException('Could not reach WiFi OTA: ${e.message}');
    } on TimeoutException {
      throw WifiOtaOpsException('Could not reach WiFi OTA: timed out');
    }
    if (response.statusCode == 404) {
      throw WifiOtaOpsException('WiFi OTA query not found', statusCode: 404);
    }
    if (response.statusCode != 200) {
      throw WifiOtaOpsException(
        'Query was refused (${response.statusCode}: ${response.body.trim()})',
        statusCode: response.statusCode,
      );
    }
    final report = ota.decodeHexBytes(response.body.trim());
    if (report == null || report.length < 5) {
      throw const WifiOtaOpsException('WiFi OTA returned a malformed report');
    }
    return report;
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
        '${ota.describeOtaError(ota.OtaCliCommand.apply, body)})',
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
