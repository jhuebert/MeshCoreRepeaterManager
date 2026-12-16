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
  });

  final BleOtaTransport transport;
  final Duration timeout;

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
    return _serial(() => _request(bleOtaCmdCli, body));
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
      final reply = await _request(bleOtaCmdOps, batch);
      final trimmed = reply.trim();
      if (trimmed.toLowerCase().startsWith('err')) {
        throw BleOtaOpsException(trimmed);
      }
      return parseOtaOpsReply(reply);
    });
  }

  Future<String> _request(int cmd, List<int> payload) async {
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

    final done = Completer<String>();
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
          done.complete(utf8.decode(buffer, allowMalformed: true));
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
      return await done.future.timeout(timeout, onTimeout: () {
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
