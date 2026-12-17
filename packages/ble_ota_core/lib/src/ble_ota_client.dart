import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:ota_core/ota_core.dart';

import 'ble_ota_policy.dart';

/// Error from the BLE OTA transport or a refused request.
class BleOtaOpsException implements Exception {
  const BleOtaOpsException(this.friendly);

  final String friendly;

  @override
  String toString() => 'BleOtaOpsException: $friendly';
}

/// GATT operations the BLE OTA client needs. The app wraps
/// `flutter_blue_plus` behind this; tests inject an in-memory transport.
abstract class BleOtaTransport {
  /// Negotiated ATT MTU, including the 3-byte ATT header.
  int get mtu;

  /// Write one request chunk. Completes when the write is accepted.
  Future<void> writeRequest(List<int> chunk);

  /// One notification payload per event from the response characteristic.
  Stream<List<int>> get notifications;

  /// Close the GATT connection and release its subscriptions.
  Future<void> close();
}

/// One logical BLE OTA session. Implemented by [BleOtaOpsClient].
abstract class BleOtaSession {
  /// Send one CLI request body, already without the `ota ` prefix.
  Future<String> cli(String subcommand);

  /// Send a batch of OTA frames as one OPS request.
  Future<OtaOpsReply> postOps(List<Uint8List> frames);

  /// Send one raw read-only OTA query frame and return the raw report frame.
  Future<Uint8List> query(Uint8List frame);

  Future<String> status();
  Future<String> stage({
    required int size,
    required String shaHex,
    required String version,
  });
  Future<String> abort();
  Future<void> close();
}

/// Chunked, sequential request/response client for the BLE OTA GATT service.
///
/// The firmware accepts one request-response exchange at a time and echoes the
/// client's sequence byte in every response chunk. [cli] and [postOps] are
/// serialized so two exchanges never interleave.
class BleOtaOpsClient implements BleOtaSession {
  BleOtaOpsClient({
    required this.transport,
    this.timeout = const Duration(seconds: 30),
    this.opsTimeout = const Duration(seconds: 120),
  });

  final BleOtaTransport transport;
  final Duration timeout;

  /// Timeout for one OPS batch. A single stream block can make the repeater
  /// reconstruct and flash a large part of the image before it can answer
  /// (for example a tiny delta into an ESP32 observer), which can take longer
  /// than the ordinary CLI/query timeout.
  final Duration opsTimeout;

  int _nextSeq = 0;
  Future<void> _queue = Future<void>.value();
  bool _closed = false;

  Future<T> _serial<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _queue = _queue.then((_) async {
      if (_closed) {
        completer.completeError(
            const BleOtaOpsException('Bluetooth update connection is closed.'));
        return;
      }
      try {
        completer.complete(await action());
      } catch (e, s) {
        completer.completeError(e, s);
      }
    });
    return completer.future;
  }

  @override
  Future<String> cli(String subcommand) async {
    final body = utf8.encode(subcommand);
    if (body.length > bleOtaMaxCliBody) {
      throw const BleOtaOpsException(
          'command is too long for Bluetooth update.');
    }
    if (body.contains(0)) {
      throw const BleOtaOpsException('command is malformed.');
    }
    return _serial(() async {
      final reply = await _requestBytes(bleOtaCmdCli, body);
      return utf8.decode(reply, allowMalformed: true);
    });
  }

  @override
  Future<String> status() => cli('status');

  @override
  Future<String> stage({
    required int size,
    required String shaHex,
    required String version,
  }) =>
      cli('stage $size $shaHex $version');

  @override
  Future<String> abort() => cli('abort');

  @override
  Future<OtaOpsReply> postOps(List<Uint8List> frames) async {
    if (frames.isEmpty) {
      throw const BleOtaOpsException('no ops in window.');
    }
    if (frames.length > otaOpsMaxFrames) {
      throw const BleOtaOpsException('too many ops in one window.');
    }
    final batch = encodeOpsBatchBytes(frames);
    if (batch.length > bleOtaMaxRequestBody) {
      throw const BleOtaOpsException('ops window is too large.');
    }
    return _serial(() async {
      final reply =
          await _requestBytes(bleOtaCmdOps, batch, requestTimeout: opsTimeout);
      final text = utf8.decode(reply, allowMalformed: true);
      final trimmed = text.trim();
      if (trimmed.toLowerCase().startsWith('err')) {
        throw BleOtaOpsException(trimmed);
      }
      return parseOtaOpsReply(text);
    });
  }

  @override
  Future<Uint8List> query(Uint8List frame) async {
    if (frame.length < 5 || frame.length > bleOtaMaxQueryFrame) {
      throw const BleOtaOpsException('query frame is too large or too small.');
    }
    return _serial(() async {
      final reply = await _requestBytes(bleOtaCmdQuery, frame);
      if (reply.length < 5 || reply[0] != otaMagic0 || reply[1] != otaMagic1) {
        final text = utf8.decode(reply, allowMalformed: true).trim();
        throw BleOtaOpsException(
            text.isNotEmpty ? text : 'Bluetooth query was not answered.');
      }
      return reply;
    });
  }

  Future<Uint8List> _requestBytes(int cmd, List<int> payload,
      {Duration? requestTimeout}) async {
    if (bleOtaRequestChunkCapacity(transport.mtu) <= 0) {
      throw const BleOtaOpsException(
          'Bluetooth link packet size is too small.');
    }
    final seq = _nextSeq;
    _nextSeq = (_nextSeq + 1) & 0xFF;
    final chunks = buildBleOtaRequestChunks(
      cmd: cmd,
      seq: seq,
      payload: payload,
      attMtu: transport.mtu,
    );

    final done = Completer<Uint8List>();
    final buffer = <int>[];
    var started = false;
    late final StreamSubscription<List<int>> sub;
    sub = transport.notifications.listen(
      (chunk) {
        if (done.isCompleted) return;
        final parsed = parseBleOtaResponseChunk(chunk);
        if (parsed == null || parsed.seq != seq) return;
        final isStart = parsed.flags & bleOtaFlagStart != 0;
        final isEnd = parsed.flags & bleOtaFlagEnd != 0;
        if (isStart) {
          buffer.clear();
          started = true;
        } else if (!started) {
          return;
        }
        if (buffer.length + parsed.payload.length > bleOtaMaxResponseBody) {
          done.completeError(
              const BleOtaOpsException('Bluetooth update reply was too long.'));
          return;
        }
        buffer.addAll(parsed.payload);
        if (isEnd) {
          done.complete(Uint8List.fromList(buffer));
        }
      },
      onError: (Object error) {
        if (!done.isCompleted) {
          done.completeError(
              BleOtaOpsException('Bluetooth link failed: $error'));
        }
      },
      onDone: () {
        if (!done.isCompleted) {
          done.completeError(
              const BleOtaOpsException('Bluetooth connection closed.'));
        }
      },
    );

    try {
      for (final chunk in chunks) {
        await transport.writeRequest(chunk);
      }
      return await done.future.timeout(requestTimeout ?? timeout,
          onTimeout: () {
        throw const BleOtaOpsException(
            'Bluetooth update did not answer (timed out).');
      });
    } on BleOtaOpsException {
      rethrow;
    } catch (e) {
      throw BleOtaOpsException('Bluetooth link failed: $e');
    } finally {
      await sub.cancel();
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await transport.close();
  }
}
