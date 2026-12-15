import 'dart:convert';
import 'dart:typed_data';

import 'dart:io';

import 'radio_plan.dart';

/// Everything needed to carry on an update after the app dies.
///
/// The frames are the exact op stream the repeater was armed with. The node
/// applies ops strictly by sequence number and keeps its staged bytes in RAM
/// while it stays powered, so replaying the saved frames from the node's
/// `next_expected` sends only what is actually missing. Nothing here is a
/// secret: the admin password is session-only and is deliberately absent.
class ResumePlan {
  const ResumePlan({
    required this.createdAt,
    required this.targetPublicKeyHex,
    required this.targetName,
    required this.imageSha256,
    required this.imageSize,
    required this.version,
    required this.targetId,
    required this.runningSha256,
    required this.frames,
    required this.radioMode,
    required this.radioPreset,
    required this.radioDurationMinutes,
    required this.enabledRadio2ForUpdate,
    required this.manualRoutePath,
    required this.transportKind,
    required this.tcpHost,
    required this.tcpPort,
    required this.bleDeviceId,
    this.nextExpected = 1,
    this.sessionId = 0,
    this.onlineFetch = false,
    this.cumulativeRetries = 0,
    this.cumulativeDuplicateOps = 0,
    this.cumulativeFailedAsks = 0,
    this.livePreset,
    this.tempArmedAt,
    this.nodeDutyCycle,
  });

  final int createdAt;
  final String targetPublicKeyHex;
  final String targetName;
  final String imageSha256;
  final int imageSize;
  final String version;
  final int targetId;
  final String runningSha256;
  final List<Uint8List> frames;

  final int radioMode;
  final LoRaPreset? radioPreset;
  final int radioDurationMinutes;
  final bool enabledRadio2ForUpdate;
  final String manualRoutePath;

  final String transportKind;
  final String tcpHost;
  final int tcpPort;
  final String? bleDeviceId;

  /// Last known node watermark, for display before the node is asked again.
  final int nextExpected;

  /// Per-arm id from `OP_STATUS_REPORT`. Non-zero only on nodes with the
  /// structured status op; a mismatch on reconnect means the repeater itself
  /// restarted and the staged bytes are gone. Zero is the legacy value.
  final int sessionId;

  /// True when the repeater downloaded the image itself (observer fetch)
  /// rather than receiving an op stream from the app. Such a plan carries
  /// no frames: it only records which verified image the node is staging,
  /// so a reconnect can offer the apply without any local image bytes.
  final bool onlineFetch;

  /// Re-send counters for the whole update, kept across pause and resume so
  /// a resumed run does not restart them at zero. Zero in records saved
  /// before they existed.
  final int cumulativeRetries;
  final int cumulativeDuplicateOps;
  final int cumulativeFailedAsks;

  /// The repeater's live preset when the radio plan was armed. A resume
  /// check that tunes the companion to the saved private preset needs this
  /// to put the companion (and the repeater) back on the mesh channel.
  /// Null in records saved before it existed.
  final LoRaPreset? livePreset;

  /// Epoch milliseconds of the last successful `tempradio` arm or renewal.
  /// The window switches back one chunk after this, which is what a resume
  /// check reports when the repeater does not answer yet.
  final int? tempArmedAt;

  /// The node's duty cycle (fraction 0..1) as read at sign-in. A resumed
  /// transfer paces by it exactly like the fresh run did; a refresh at
  /// resume time replaces it when the node answers.
  final double? nodeDutyCycle;

  static const int format = 1;

  static Map<String, dynamic>? _presetToJson(LoRaPreset? preset) =>
      preset == null
          ? null
          : {
              'f': preset.frequencyHz,
              'b': preset.bandwidthHz,
              's': preset.spreadingFactor,
              'c': preset.codingRate,
            };

  /// Null when [value] is absent or malformed.
  static LoRaPreset? _presetFromJson(dynamic value) {
    if (value is! Map<String, dynamic>) return null;
    final f = value['f'];
    final b = value['b'];
    final s = value['s'];
    final c = value['c'];
    if (f is! int || b is! int || s is! int || c is! int) return null;
    return LoRaPreset(
        frequencyHz: f, bandwidthHz: b, spreadingFactor: s, codingRate: c);
  }

  Map<String, dynamic> toJson() => {
        'v': format,
        'at': createdAt,
        'pub': targetPublicKeyHex,
        'name': targetName,
        'sha': imageSha256,
        'size': imageSize,
        'ver': version,
        'tid': targetId,
        'run': runningSha256,
        'mode': radioMode,
        'preset': _presetToJson(radioPreset),
        'dur': radioDurationMinutes,
        'r2': enabledRadio2ForUpdate,
        'path': manualRoutePath,
        'tr': transportKind,
        'host': tcpHost,
        'port': tcpPort,
        'ble': bleDeviceId,
        'next': nextExpected,
        'sid': sessionId,
        'fetch': onlineFetch,
        'ret': cumulativeRetries,
        'dup': cumulativeDuplicateOps,
        'fask': cumulativeFailedAsks,
        'live': _presetToJson(livePreset),
        'tarm': tempArmedAt,
        'duty': nodeDutyCycle,
      };

  static ResumePlan? fromJson(
      Map<String, dynamic> json, List<Uint8List> frames) {
    if (json['v'] != format) return null;
    final preset = json['preset'];
    LoRaPreset? radioPreset;
    if (preset is Map<String, dynamic>) {
      radioPreset = _presetFromJson(preset);
      if (radioPreset == null) return null;
    } else if (preset != null) {
      return null;
    }
    // The live preset follows the same rule as the plan preset: present
    // but malformed means the record is corrupt.
    final live = json['live'];
    LoRaPreset? livePreset;
    if (live is Map<String, dynamic>) {
      livePreset = _presetFromJson(live);
      if (livePreset == null) return null;
    } else if (live != null) {
      return null;
    }
    // Old records predate the live preset, the arm time and the duty cycle.
    final tarm = json['tarm'];
    final tempArmedAt = tarm is int ? tarm : null;
    final duty = json['duty'];
    final nodeDutyCycle =
        duty is num && duty > 0 && duty <= 1 ? duty.toDouble() : null;
    final at = json['at'];
    final size = json['size'];
    final tid = json['tid'];
    final port = json['port'];
    final mode = json['mode'];
    final dur = json['dur'];
    final next = json['next'];
    if (at is! int ||
        size is! int ||
        tid is! int ||
        port is! int ||
        mode is! int ||
        dur is! int) {
      return null;
    }
    if (next is! int) return null;
    final sid = json['sid'];
    final sessionId = sid is int ? sid : 0; // old records had no session id
    // Old records predate observer downloads and have no fetch flag.
    final onlineFetch = json['fetch'] == true;
    final ret = json['ret'];
    final cumulativeRetries = ret is int && ret > 0
        ? ret
        : 0; // old records had no counters; negatives are corrupt
    final dup = json['dup'];
    final cumulativeDuplicateOps = dup is int && dup > 0 ? dup : 0;
    final fask = json['fask'];
    final cumulativeFailedAsks = fask is int && fask > 0 ? fask : 0;
    String? str(String key) => json[key] is String ? json[key] as String : null;
    final pub = str('pub');
    final sha = str('sha');
    if (pub == null || sha == null) return null;
    return ResumePlan(
      createdAt: at,
      targetPublicKeyHex: pub,
      targetName: str('name') ?? '',
      imageSha256: sha,
      imageSize: size,
      version: str('ver') ?? '',
      targetId: tid,
      runningSha256: str('run') ?? '',
      frames: frames,
      radioMode: mode,
      radioPreset: radioPreset,
      radioDurationMinutes: dur,
      enabledRadio2ForUpdate: json['r2'] == true,
      manualRoutePath: str('path') ?? '',
      transportKind: str('tr') ?? 'tcp',
      tcpHost: str('host') ?? '127.0.0.1',
      tcpPort: port,
      bleDeviceId: str('ble'),
      nextExpected: next,
      sessionId: sessionId,
      onlineFetch: onlineFetch,
      cumulativeRetries: cumulativeRetries,
      cumulativeDuplicateOps: cumulativeDuplicateOps,
      cumulativeFailedAsks: cumulativeFailedAsks,
      livePreset: livePreset,
      tempArmedAt: tempArmedAt,
      nodeDutyCycle: nodeDutyCycle,
    );
  }
}

/// Atomic read/write of one [ResumePlan] file. A corrupt or unknown-format
/// file is dropped rather than allowed to block the app: it is only a
/// convenience for recovering an upload, never the firmware library itself.
class ResumeStore {
  ResumeStore(this.file);

  final File file;

  static final Uint8List _magic = Uint8List.fromList([0x4D, 0x43, 0x52, 0x4D]);
  static const int _maxMeta = 1 << 20;
  static const int _maxFrames = 100000;

  Future<ResumePlan?> load() async {
    Uint8List bytes;
    try {
      if (!await file.exists()) return null;
      bytes = await file.readAsBytes();
    } catch (_) {
      return null;
    }
    final plan = decode(bytes);
    if (plan == null) {
      await clear();
    }
    return plan;
  }

  Future<void> save(ResumePlan plan) async {
    final bytes = encode(plan);
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsBytes(bytes, flush: true);
    await tmp.rename(file.path);
  }

  Future<void> clear() async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {
      // A stale record is harmless — a later save replaces it.
    }
  }

  static Uint8List encode(ResumePlan plan) {
    final meta = utf8.encode(jsonEncode(plan.toJson()));
    final size = 4 +
        4 +
        4 +
        meta.length +
        4 +
        plan.frames.fold<int>(0, (n, f) => n + 2 + f.length);
    final bytes = ByteData(size);
    var at = 0;
    for (final b in _magic) {
      bytes.setUint8(at++, b);
    }
    bytes.setUint32(at, ResumePlan.format, Endian.little);
    at += 4;
    bytes.setUint32(at, meta.length, Endian.little);
    at += 4;
    for (final b in meta) {
      bytes.setUint8(at++, b);
    }
    bytes.setUint32(at, plan.frames.length, Endian.little);
    at += 4;
    for (final frame in plan.frames) {
      bytes.setUint16(at, frame.length, Endian.little);
      at += 2;
      for (final b in frame) {
        bytes.setUint8(at++, b);
      }
    }
    return bytes.buffer.asUint8List();
  }

  static ResumePlan? decode(List<int> input) {
    try {
      final raw = Uint8List.fromList(input);
      final bytes = ByteData.sublistView(raw);
      if (raw.length < 16) return null;
      for (var i = 0; i < _magic.length; i++) {
        if (bytes.getUint8(i) != _magic[i]) return null;
      }
      if (bytes.getUint32(4, Endian.little) != ResumePlan.format) return null;
      final metaLen = bytes.getUint32(8, Endian.little);
      if (metaLen > _maxMeta || 12 + metaLen + 4 > bytes.lengthInBytes) {
        return null;
      }
      final decoded =
          jsonDecode(utf8.decode(Uint8List.sublistView(raw, 12, 12 + metaLen)));
      if (decoded is! Map<String, dynamic>) return null;
      var at = 12 + metaLen;
      final count = bytes.getUint32(at, Endian.little);
      at += 4;
      if (count > _maxFrames) return null;
      final frames = <Uint8List>[];
      for (var i = 0; i < count; i++) {
        final len = bytes.getUint16(at, Endian.little);
        at += 2;
        if (at + len > bytes.lengthInBytes) return null;
        frames
            .add(Uint8List.fromList(Uint8List.sublistView(raw, at, at + len)));
        at += len;
      }
      if (at != bytes.lengthInBytes) return null;
      return ResumePlan.fromJson(decoded, frames);
    } catch (_) {
      return null;
    }
  }
}
