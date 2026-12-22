import 'dart:async';

import 'crc.dart';
import 'framer.dart';

/// BLE transport for one DFU connection. Control writes go to the control
/// point, packet writes to the packet characteristic, and [notifications]
/// carries control-point notifications.
abstract class DfuTransport {
  Future<void> writeControl(List<int> bytes);
  Future<void> writePacket(List<int> bytes);
  Stream<List<int>> get notifications;
}

/// Drives one Secure DFU transfer over an injected BLE transport.
///
/// One object is open at a time. Each packet write is awaited through its
/// packet receipt; a lost receipt or a CRC mismatch resends from the last
/// acknowledged offset, never by guessing. Anything it cannot prove is
/// thrown, not treated as delivered.
class DfuSession {
  DfuSession({
    required this.transport,
    this.packetSize = 512,
    this.prn = 1,
    this.responseTimeout = const Duration(seconds: 10),
    this.maxRetries = 3,
  }) {
    if (packetSize <= 0) {
      throw ArgumentError.value(packetSize, 'packetSize', 'must be positive');
    }
    if (prn < 0 || prn > 0xFFFF) {
      throw ArgumentError.value(prn, 'prn', 'out of range');
    }
    if (maxRetries < 0) {
      throw ArgumentError.value(maxRetries, 'maxRetries', 'out of range');
    }
  }

  final DfuTransport transport;
  final int packetSize;
  final int prn;
  final Duration responseTimeout;
  final int maxRetries;

  /// Set by the app when the operator pauses the transfer.
  bool cancelRequested = false;

  final List<List<int>> _pending = [];
  final List<Completer<List<int>>> _waiters = [];

  /// Send the init packet object, then the application object.
  /// [onProgress] reports acknowledged bytes of `initPacket + firmware`.
  Future<void> transfer({
    required List<int> initPacket,
    required List<int> firmware,
    void Function(int acknowledged, int total)? onProgress,
  }) async {
    if (initPacket.isEmpty) {
      throw const DfuSizeException('init packet is empty');
    }
    if (firmware.isEmpty) {
      throw const DfuSizeException('firmware image is empty');
    }
    final total = initPacket.length + firmware.length;
    var acknowledged = 0;
    void report() => onProgress?.call(acknowledged, total);

    final sub = transport.notifications.listen((bytes) {
      if (_waiters.isEmpty) {
        _pending.add(bytes);
      } else {
        _waiters.removeAt(0).complete(bytes);
      }
    });
    try {
      // SET_PRN is fire-and-forget: the bootloader does not answer it.
      await transport.writeControl(dfuSetPrn(prn));
      acknowledged += await _transferObject(
        DfuObjectType.command,
        initPacket,
        report: report,
      );
      acknowledged += await _transferObject(
        DfuObjectType.data,
        firmware,
        report: report,
      );
      report();
    } finally {
      await sub.cancel();
    }
  }

  Future<List<int>> _nextNotification() {
    if (_pending.isNotEmpty) {
      return Future<List<int>>.value(_pending.removeAt(0));
    }
    final waiter = Completer<List<int>>();
    _waiters.add(waiter);
    return waiter.future.timeout(
      responseTimeout,
      onTimeout: () => throw const DfuProtocolException(
        'timed out waiting for a DFU response',
      ),
    );
  }

  /// One control write plus its mandatory response.
  Future<DfuResponse> _command(List<int> bytes, int expectedOpcode) async {
    await transport.writeControl(bytes);
    final response = parseDfuResponse(await _nextNotification());
    if (response.opcode != expectedOpcode) {
      throw DfuProtocolException('expected response to 0x'
          '${expectedOpcode.toRadixString(16)}, got 0x'
          '${response.opcode.toRadixString(16)}');
    }
    return response;
  }

  /// Transfer one object, resuming from the bootloader's own watermark.
  /// Returns the number of acknowledged bytes in this object.
  Future<int> _transferObject(
    int objectType,
    List<int> payload, {
    required void Function() report,
  }) async {
    if (payload.isEmpty) {
      throw const DfuSizeException('empty object');
    }
    final info = parseSelectResponse(
        await _command(dfuSelect(objectType), DfuOpcode.select));
    if (info.maxSize <= 0) {
      throw const DfuSizeException('bootloader reported no object room');
    }
    var sent = 0;
    while (sent < payload.length) {
      final end = (sent + info.maxSize).clamp(0, payload.length);
      final object = payload.sublist(sent, end);
      // The watermark from SELECT belongs to the first object only; every
      // later object starts empty.
      sent += await _sendOneObject(
        objectType,
        object,
        info,
        startOffset: sent == 0 ? info.offset : 0,
      );
      report();
    }
    return sent;
  }

  /// Create, fill, checksum and execute one bootloader-sized object.
  Future<int> _sendOneObject(
    int objectType,
    List<int> object,
    DfuObjectInfo limits, {
    required int startOffset,
  }) async {
    if (object.length > limits.maxSize) {
      throw DfuSizeException('object is ${object.length} bytes, '
          'bootloader takes ${limits.maxSize}');
    }
    var acknowledged = startOffset;
    if (acknowledged > object.length) {
      throw const DfuSizeException('bootloader holds more than the object');
    }
    if (acknowledged == object.length && limits.crc32 == crc32(object)) {
      await _execute();
      return acknowledged;
    }
    if (acknowledged != 0 &&
        limits.crc32 != crc32(object.sublist(0, acknowledged))) {
      acknowledged = 0;
    }
    if (acknowledged != object.length) {
      await _command(dfuCreate(objectType, object.length), DfuOpcode.create);
      acknowledged = await _sendChunks(object, acknowledged);
    }
    final check = parseCalcResponse(
        await _command(dfuCalcChecksum(), DfuOpcode.calcChecksum));
    if (check.offset != object.length || check.crc32 != crc32(object)) {
      throw const DfuProtocolException('checksum mismatch after transfer');
    }
    await _execute();
    return object.length;
  }

  Future<void> _execute() async {
    final response = await _command(dfuExecute(), DfuOpcode.execute);
    if (!isSuccessFor(response, DfuOpcode.execute)) {
      throw DfuProtocolException(
          'execute refused with result 0x${response.result.toRadixString(16)}');
    }
  }

  /// Send [object] from [startOffset], waiting for each receipt. On a bad
  /// CRC or a missing receipt, resends from the last acknowledged offset.
  /// Throws after [maxRetries] full rounds of resends.
  Future<int> _sendChunks(List<int> object, int startOffset) async {
    var acknowledged = startOffset;
    var lastGood = startOffset;
    var retries = 0;
    while (acknowledged < object.length) {
      if (cancelRequested) {
        throw const DfuProtocolException('transfer cancelled');
      }
      final end = (acknowledged + packetSize).clamp(0, object.length);
      await transport.writePacket(object.sublist(acknowledged, end));
      if (prn == 0) {
        acknowledged = end;
        lastGood = acknowledged;
        continue;
      }
      DfuResponse? receipt;
      try {
        receipt = parseDfuResponse(await _nextNotification());
      } on DfuProtocolException {
        receipt = null;
      }
      if (receipt == null ||
          receipt.opcode != DfuOpcode.calcChecksum ||
          receipt.result != DfuResult.success) {
        if (++retries > maxRetries) {
          throw const DfuProtocolException('packet receipts did not arrive');
        }
        acknowledged = lastGood;
        continue;
      }
      final info = parseCalcResponse(receipt);
      if (info.offset > object.length ||
          info.crc32 != crc32(object.sublist(0, info.offset))) {
        if (++retries > maxRetries) {
          throw const DfuProtocolException('packet checksum mismatch');
        }
        // The receipt claims bytes the checksum does not prove. Trust
        // nothing beyond the last acknowledged offset.
        acknowledged = lastGood;
        continue;
      }
      acknowledged = info.offset.clamp(0, end);
      lastGood = acknowledged;
      retries = 0;
    }
    return acknowledged;
  }
}
