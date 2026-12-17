import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:companion_client/companion_client.dart';
import 'package:crypto/crypto.dart';
import 'package:device_link/device_link.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_protocol/mesh_protocol.dart';
import 'package:meshcore_repeater_manager/app_state.dart';
import 'package:meshcore_repeater_manager/services/firmware_library.dart';
import 'package:meshcore_repeater_manager/services/radio_plan.dart';
import 'package:meshcore_repeater_manager/services/resume_store.dart';
import 'package:meshcore_repeater_manager/services/update_flow.dart';
import 'package:ota_core/ota_core.dart';

import 'support.dart';

/// A fake companion with a fork-firmware repeater behind it, speaking real
/// companion frames and the fork's OTA op interpreter. Exercises the app's
/// whole OTA path: login → probe → stage → wire transfer → ready → apply →
/// post-reboot verify. Stateful like the real node, including SHA-gated
/// apply.
class _RebootReplyLostClient extends CompanionClient {
  _RebootReplyLostClient(super.link);

  @override
  Future<String> remoteCli(Contact target, String command,
      {Duration timeout = const Duration(seconds: 45)}) async {
    if (command == 'ota apply' || command == 'ota rollback') {
      throw CompanionTimeoutException('reboot raced the CLI reply');
    }
    return super.remoteCli(target, command, timeout: timeout);
  }
}

/// Fails the first `ota status` CLI call as a lost reply, then delegates.
class _ThrowFirstStatusClient extends CompanionClient {
  _ThrowFirstStatusClient(super.link);

  int statusCalls = 0;
  bool alwaysThrow = false;

  @override
  Future<String> remoteCli(Contact target, String command,
      {Duration timeout = const Duration(seconds: 45)}) async {
    if (command == 'ota status' && (alwaysThrow || statusCalls++ == 0)) {
      throw CompanionTimeoutException('status reply lost');
    }
    return super.remoteCli(target, command, timeout: timeout);
  }
}

/// Requests a pause while the `ota stage` command is running.
class _CancelOnStageClient extends CompanionClient {
  _CancelOnStageClient(super.link, this.app);

  final AppState app;

  @override
  Future<String> remoteCli(Contact target, String command,
      {Duration timeout = const Duration(seconds: 45)}) async {
    if (command.startsWith('ota stage')) app.requestCancel();
    return super.remoteCli(target, command, timeout: timeout);
  }
}

/// Drops the link on the first radio retune (as a companion rebooting
/// during `CMD_SET_RADIO_PARAMS` would), then comes back through the
/// passive reconnect the app arms on an unexpected drop.
class _DropOnceOnRadioLink extends FakeDeviceLink {
  _DropOnceOnRadioLink() : super(snr: 6.0, rssi: -70);

  bool _dropped = false;

  @override
  Future<void> setRadioParams(RadioParams params, {bool? clientRepeat}) async {
    if (!_dropped) {
      _dropped = true;
      simulateDrop();
      unawaited(Future<void>.delayed(
          const Duration(milliseconds: 10), simulatePassiveConnect));
      throw const DeviceCommandError.disconnected(message: 'BLE not connected');
    }
    return super.setRadioParams(params, clientRepeat: clientRepeat);
  }
}

/// Saves and applies the requested preset, then drops the link before
/// replying — stock companion firmware persists prefs before touching the
/// radio, so after passive recovery it already reports the requested preset.
class _SaveThenDropRadioLink extends FakeDeviceLink {
  _SaveThenDropRadioLink() : super(snr: 6.0, rssi: -70);

  bool _dropped = false;

  @override
  Future<void> setRadioParams(RadioParams params, {bool? clientRepeat}) async {
    await super.setRadioParams(params, clientRepeat: clientRepeat);
    if (!_dropped) {
      _dropped = true;
      simulateDrop();
      unawaited(Future<void>.delayed(
          const Duration(milliseconds: 10), simulatePassiveConnect));
      throw const DeviceCommandError.disconnected(message: 'BLE not connected');
    }
  }
}

/// Gates the second companion radio write (the restore after an armed
/// failure) so a test can observe what the UI publishes while cleanup is
/// still running.
class _GatedRestoreLink extends FakeDeviceLink {
  _GatedRestoreLink() : super(snr: 6.0, rssi: -70);

  final Completer<void> restoreEntered = Completer<void>();
  final Completer<void> restoreGate = Completer<void>();
  int writes = 0;

  @override
  Future<void> setRadioParams(RadioParams params, {bool? clientRepeat}) async {
    writes++;
    if (writes == 2) {
      if (!restoreEntered.isCompleted) restoreEntered.complete();
      await restoreGate.future;
    }
    return super.setRadioParams(params, clientRepeat: clientRepeat);
  }
}

/// Drops the first `ota apply` request entirely (no reply, no apply), then
/// behaves normally — models a lost command on a busy mesh.
class _LostFirstApplyClient extends CompanionClient {
  _LostFirstApplyClient(super.link);

  int applyCalls = 0;

  @override
  Future<String> remoteCli(Contact target, String command,
      {Duration timeout = const Duration(seconds: 45)}) async {
    if (command == 'ota apply') {
      applyCalls++;
      if (applyCalls == 1) {
        throw CompanionTimeoutException('apply request was lost');
      }
    }
    return super.remoteCli(target, command, timeout: timeout);
  }
}

class _FakeCompanion {
  _FakeCompanion() {
    _running = _pattern(0x11, 8192);
    _previousImage = Uint8List(0);
  }

  /// The repeater's contact record as known by the companion.
  final Contact target = Contact(
    publicKey: Uint8List.fromList(
        List<int>.generate(32, (i) => (0x30 + i * 3) & 0xFF)),
    name: 'tower-1',
    advType: advTypeRepeater,
  );

  late Uint8List _running;
  Uint8List? _staging;
  String _nodeVersion = 'v1.17.0';
  String? _previousVersion;
  Uint8List _previousImage = Uint8List(0);

  // arm state (what `ota stage` registers)
  bool _armValid = false;
  int _armSize = 0;
  List<int> _armSha = const [];
  int _armToken = 0;

  /// Test seam: override the target id the fake node reports in OP_INFO;
  /// 0 = report the Xiao_S3_WIO_repeater id (the default).
  int infoTargetOverride = 0;

  /// Test seam: drop OP_INFO requests silently (pre-handshake firmware).
  bool infoSilent = false;

  /// Test seam: drop OP_BLOCK_HASH requests silently (a node without the
  /// block-hash ops; Tier 1 must not need them).
  bool blockHashSilent = false;

  /// Test seam: hold OP_INFO replies until completed, and count gated
  /// requests (stop-during-Tier-1 test freezes the freshness check here).
  Completer<void>? infoGate;
  int gatedInfoRequests = 0;

  /// Test seam: override the slot size the fake node reports in OP_INFO
  /// (0x200000 is the default); 0 models a node with no OTA slot.
  int infoSlotSize = 0x200000;

  /// Test seam: have `ota status` report the unsupported state.
  bool reportUnsupported = false;

  /// Test seam: keep `ota status` reporting staging (SHA verify pending) for
  /// this many reads before flipping to ready — models the commit race.
  int readyPollsDelay = 0;

  /// Test seam: have `ota status` answer with an unparseable reply this many
  /// times, then answer normally.
  int garbageStatusReads = 0;

  /// Test seam: canned `ota status` replies served before the real state,
  /// modelling a stale reply generated before a reboot arriving late.
  final List<String> statusReplyQueue = [];

  /// Test seam: make the `ota status` CLI throw (link failure), ignoring
  /// [garbageStatusReads].
  bool statusCommandThrows = false;

  /// Test seam: refuse every `ota stage` arm (e.g. the inactive slot is too
  /// small for this image).
  bool stageRefused = false;

  /// Test seam: advertise the new capability API and answer its ops.
  bool advertiseNewOps = false;

  /// Test seam: advertise OTA_FEAT_STREAM and apply stream blocks.
  bool advertiseStream = false;
  final _streamParts = <int>[];
  int _streamOrig = 0;
  final _lzParts = <int>[];
  int _lzOrig = 0;

  /// Test seam: the codecs byte `ota status` advertises. Defaults to the
  /// pre-LZ124 ESP32 profile (plain DEFLATE only).
  int statusCodecs = otaCodecDeflate;

  /// Op counters for compat assertions (which encodings the app chose).
  int streamChunks = 0;
  int literalZChunks = 0;
  int maxLiteralZData = 0;
  bool pingSilent = false;
  int _sessionId = 0; // minted at OP_START, like the firmware

  /// Test seam: abort() invocations.
  int abortCount = 0;

  /// Test seams: lose the companion link (further binary sends fail with
  /// [dropLinkError], a disconnect by default) once this many binary
  /// requests, or OP_ASKs, have been handled.
  int binaryRequests = 0;

  /// Test seam: when each binary request arrived. Together with
  /// [tempradioCommandTimes] this orders a renewal against the next
  /// transfer op.
  final List<DateTime> binaryRequestTimes = <DateTime>[];
  int? dropLinkAfterBinaryRequests;
  int asks = 0;
  int? dropLinkAfterAsks;
  Object? dropLinkError;

  /// Test seam: silently lose this many initial stream ops, as a lossy
  /// relay would, so the transfer has to re-send a window.
  int dropStreamOps = 0;

  void _maybeDropLink(bool reached) {
    if (!reached) return;
    link.rawTxError = dropLinkError ??
        const DeviceCommandError.disconnected(message: 'simulated link drop');
    link.simulateDrop();
  }

  /// Test seam: observe `tempradio` arm/restore commands.
  final List<String> tempradioCommands = <String>[];

  /// Test seam: when each `tempradio` command arrived, parallel to
  /// [tempradioCommands].
  final List<DateTime> tempradioCommandTimes = <DateTime>[];

  /// Test seam: drop (never answer) this many leading `tempradio`
  /// commands, as a node still on its temporary channel is unreachable
  /// from the live preset. [tempradioDropped] counts them.
  int tempradioMisses = 0;
  int tempradioDropped = 0;

  /// Number of OP_STAGED_HASH requests answered, including refusals.
  int stagedHashQueries = 0;

  /// Reply to the read-only radio2 status query used during probe.
  String radio2StatusReply = 'off; preset=0,0,0,0';

  /// Override for a `radio2 <preset>` command; null succeeds.
  String? radio2CommandReply;

  /// Reply to the `get dutycycle` read used during probe; null answers
  /// like old firmware (unknown command).
  String? dutycycleReply;

  bool get isStaging => _staging != null;

  // op-interpreter state
  int _expect = 1;
  int _written = 0;
  int _size = 0;
  List<int> _expectedSha = const [];
  bool _ready = false;

  /// err= code for the CLI replies; 4 = SHA gate refused the staged image.
  int _error = 0;

  /// Test seam: leave the node in a stranded partial staging.
  void forceStaging({int size = 1452512, int off = 933485}) {
    _staging = Uint8List(size);
    _size = size;
    _written = off;
    _expect = 5086;
    _ready = false;
    _error = 0;
  }

  /// Test seam: leave the node holding [bytes] as its staged prefix.
  void setStagedBytes(Uint8List bytes) {
    _staging = Uint8List.fromList(bytes);
    _size = bytes.length;
    _written = bytes.length;
    _expect = 2;
    _ready = false;
    _error = 0;
  }

  /// Test seam: leave the node holding a verified staging nobody applied.
  void forceReady() {
    _staging = Uint8List(100);
    _size = 100;
    _written = 100;
    _expect = 2;
    _ready = true;
    _error = 0;
  }

  FakeDeviceLink link = FakeDeviceLink(snr: 6.0, rssi: -70);

  Uint8List get stagedImage => Uint8List.sublistView(_staging!, 0, _written);
  String get nodeVersion => _nodeVersion;

  static Uint8List _pattern(int seed, int length) => Uint8List.fromList(
      List<int>.generate(length, (i) => (i * seed + 17) & 0xFF));

  void debugSetRunning(Uint8List image) => setRunningForTest(image);

  Future<void> boot() async {
    await link.connect();
    link.frameHandler = _onCommandFrame;
    link.binaryRequestHandler = _onBinaryRequest;
  }

  void setRunningForTest(Uint8List image) {
    _running = Uint8List.fromList(image);
  }

  void _onCommandFrame(Uint8List frame) {
    if (frame.isEmpty) return;
    switch (frame[0]) {
      case cmdAppStart:
        _pushSelfInfo();
        break;
      case cmdGetContacts:
        _pushContacts();
        break;
      case cmdSendLogin:
        _pushLoginOk();
        break;
      case cmdSendTxtMsg:
        _enqueueCliReply(_decodeCliCommand(frame));
        break;
      case cmdSyncNextMessage:
        _pushNextMessage();
        break;
    }
  }

  // --- companion side ------------------------------------------------------

  /// `RESP_CODE_SELF_INFO`, in the field order [ParsedSelfInfo.parse] reads.
  void _pushSelfInfo() {
    final w = BufferWriter();
    w.writeByte(respCodeSelfInfo);
    w.writeByte(advTypeRepeater);
    w.writeByte(20); // tx power dBm
    w.writeByte(22); // max tx power dBm
    w.writeBytes(target.publicKey);
    w.writeInt32Le(0); // latitude
    w.writeInt32Le(0); // longitude
    w.writeByte(0); // multi_acks
    w.writeByte(0); // advert_loc_policy
    w.writeByte(0); // telemetry
    w.writeByte(0); // manual_add_contacts
    w.writeUInt32Le(910525); // frequency, kHz
    w.writeUInt32Le(62500); // bandwidth, Hz
    w.writeByte(7); // spreading factor
    w.writeByte(5); // coding rate
    w.writeCString('bench-companion', 32);
    link.simulatePush(w.toBytes());
  }

  void _pushContacts() {
    link.simulatePush(Uint8List.fromList([respCodeContactsStart, 1, 0, 0, 0]));
    link.simulatePush(Uint8List.fromList(
        [respCodeContact, ...target.toCompanionFrameBody()]));
    link.simulatePush(Uint8List.fromList([respCodeEndOfContacts, 0, 0, 0, 0]));
  }

  void _pushLoginOk() {
    // [PUSH_CODE_LOGIN_SUCCESS, is_admin=1, prefix(6), ...]
    link.simulatePush(Uint8List.fromList([
      pushCodeLoginSuccess,
      1,
      ...target.publicKey.sublist(0, 6),
      0,
      0,
      0,
      0,
      7,
      14
    ]));
  }

  String _decodeCliCommand(Uint8List frame) {
    // [cmd, txt_type, attempt, ts(4), prefix(6), text..., 0]
    const textStart = 1 + 1 + 1 + 4 + 6;
    final end = frame.indexOf(0, textStart);
    return String.fromCharCodes(
        end >= 0 ? frame.sublist(textStart, end) : frame.sublist(textStart));
  }

  String? _pendingReply;

  void _enqueueCliReply(String command) {
    if (command.startsWith('tempradio ') && tempradioMisses > 0) {
      tempradioMisses--;
      tempradioDropped++;
      return;
    }
    if (statusCommandThrows && command == 'ota status') {
      // The companion answers the CLI request with an error frame; the
      // caller sees the failure exactly as a refused/timeout CLI would
      // surface it.
      link.simulatePush(Uint8List.fromList([respCodeErr, 0x01]));
      return;
    }
    _pendingReply = _cliReply(command);
    link.simulatePush(Uint8List.fromList([pushCodeMsgWaiting]));
  }

  void _pushNextMessage() {
    final reply = _pendingReply;
    _pendingReply = null;
    if (reply == null) {
      link.simulatePush(Uint8List.fromList([respCodeNoMoreMessages]));
      return;
    }
    final w = BufferWriter();
    w.writeByte(respCodeContactMsgRecvV3);
    w.writeByte(6); // snr
    w.writeByte(0);
    w.writeByte(0);
    w.writeBytes(target.publicKey.sublist(0, 6));
    w.writeByte(0xFF);
    w.writeByte(txtTypeCliData);
    w.writeUInt32Le(1700000000);
    w.writeBytes([...reply.codeUnits, 0]);
    link.simulatePush(w.toBytes());
  }

  // --- the repeater: ota CLI + op interpreter ------------------------------

  String _runningSha16() => sha256
      .convert(_running)
      .bytes
      .sublist(0, 8)
      .map((b) => b.toRadixString(16).padLeft(2, '0'))
      .join();

  String _state() {
    if (_error != 0) return 'error';
    if (_ready) {
      if (readyPollsDelay > 0) {
        readyPollsDelay--;
        if (_written > 0) return 'staging';
      }
      return 'ready';
    }
    if (_written > 0) return 'staging';
    return 'idle';
  }

  String _cliReply(String command) {
    if (command == 'ota status') {
      if (statusReplyQueue.isNotEmpty) return statusReplyQueue.removeAt(0);
      if (garbageStatusReads > 0) {
        garbageStatusReads--;
        return 'Err - unknown command';
      }
      return 'running=$_nodeVersion sha=${_runningSha16()} '
          'state=${reportUnsupported ? 'unsupported' : _state()} '
          'size=$_size off=$_written err=$_error';
    }
    if (command == 'version') return '$_nodeVersion (Build: Nov 11 2026)';
    if (command == 'radio2 status') return radio2StatusReply;
    if (command.startsWith('radio2 ')) {
      return radio2CommandReply ?? 'OK - radio2 914,125,9,5';
    }
    if (command == 'get dutycycle') {
      return dutycycleReply ?? 'Err - unknown command';
    }
    if (command.startsWith('tempradio ')) {
      tempradioCommands.add(command);
      tempradioCommandTimes.add(DateTime.now());
      return 'OK - temp params for ${command.split(',').last} mins';
    }
    if (command == 'ota abort') {
      abortCount++;
      _resetStaging();
      return 'OK - aborted';
    }
    if (command.startsWith('ota stage ')) {
      if (stageRefused) return 'Err - image is larger than the inactive slot';
      final parts = command.split(' ');
      // ota stage <size> <sha256hex> <ver>
      final size = int.tryParse(parts.length > 2 ? parts[2] : '');
      if (size == null || parts.length < 4) {
        return 'Err - size must be 1..2147483647';
      }
      final shaHex = parts[3];
      if (shaHex.length != 64) return 'Err - sha256 must be 64 hex chars';
      _armValid = true;
      _armSize = size;
      _armSha = _hexToBytes(shaHex);
      _armToken = 0xDEADBEEF;
      return 'OK - staging armed (size=$size) token=deadbeef';
    }
    if (command == 'ota apply') {
      if (!_ready) return 'Err - no verified staging (see ota status)';
      _previousImage = Uint8List.fromList(_running);
      _previousVersion = _nodeVersion;
      _running = Uint8List.fromList(_staging!);
      _nodeVersion = 'v1.18.0-r4';
      _resetStaging();
      return 'OK - applied; rebooting';
    }
    if (command == 'ota rollback') {
      if (_previousImage.isNotEmpty) {
        _running = _previousImage;
        _nodeVersion = _previousVersion ?? _nodeVersion;
        _previousImage = Uint8List(0);
        _previousVersion = null;
      }
      _resetStaging();
      return 'OK - rolling back; rebooting';
    }
    return 'Err - unknown command';
  }

  void _resetStaging() {
    _staging = null;
    _written = 0;
    _size = 0;
    _expect = 1;
    _ready = false;
    _error = 0;
    _armValid = false;
  }

  static List<int> _hexToBytes(String hex) => List<int>.generate(
      hex.length ~/ 2,
      (i) => int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16));

  Future<void> _onBinaryRequest(
      Contact contact, List<int> reqData, int tag) async {
    binaryRequests++;
    binaryRequestTimes.add(DateTime.now());
    if (reqData.length < 2 || reqData[0] != reqTypeOta) return;
    final flen = reqData[1];
    if (reqData.length < 2 + flen) return;
    final frame = Uint8List.fromList(reqData.sublist(2, 2 + flen));
    if (infoGate != null && frame.length >= 3 && frame[2] == otaOpInfo) {
      gatedInfoRequests++;
      await infoGate!.future;
    }
    if (dropStreamOps > 0 &&
        frame.length >= 3 &&
        (frame[2] == otaOpLiteral ||
            frame[2] == otaOpCopy ||
            frame[2] == otaOpLiteralZ ||
            frame[2] == otaOpStreamChunk ||
            frame[2] == otaOpEnd)) {
      dropStreamOps--;
      return;
    }
    for (final response in _handleOtaFrame(frame)) {
      link.simulatePush(Uint8List.fromList([
        pushCodeBinaryResponse,
        0, // reserved
        ...contact.publicKey.sublist(0, 6),
        tag & 0xFF,
        (tag >> 8) & 0xFF,
        (tag >> 16) & 0xFF,
        (tag >> 24) & 0xFF,
        ...response,
      ]));
    }
    _maybeDropLink(dropLinkAfterBinaryRequests != null &&
        binaryRequests >= dropLinkAfterBinaryRequests!);
  }

  Uint8List _handleInfoRequest() {
    // Canned node matching the Xiao_S3_WIO_repeater target id the flow
    // tests select.
    const maxLiteral = 173; // OTA_MAX_LITERAL in the firmware
    final sha = sha256.convert(_running).bytes;
    final body = <int>[
      otaWireVersion,
      ..._le32(infoTargetOverride != 0 ? infoTargetOverride : _targetIdForTest),
      ..._le32(infoSlotSize), // slot size
      ..._le16(maxLiteral),
      ..._le32(otaFeatDelta |
          otaFeatApply |
          (advertiseNewOps
              ? otaFeatStagedHash | otaFeatStatus | otaFeatPing
              : 0) |
          (advertiseStream ? otaFeatStream : 0)),
      ..._padded32(utf8.encode(_nodeVersion)),
      ...sha,
    ];
    return buildOp(otaOpInfoReport, body: body);
  }

  /// Apply one inflated stream block's tokens, mirroring the firmware.
  bool _applyStreamTokens(List<int> plain) {
    int u16(int at) => plain[at] | (plain[at + 1] << 8);
    int u32(int at) =>
        plain[at] |
        (plain[at + 1] << 8) |
        (plain[at + 2] << 16) |
        (plain[at + 3] << 24);
    void copyFromBase(int off, int len) {
      _staging!
          .setRange(_written, _written + len, _running.sublist(off, off + len));
      _written += len;
    }

    var at = 0;
    while (at < plain.length) {
      final tok = plain[at];
      if (tok == 0xFF) {
        if (plain.length - at < 7) return false;
        final off = u32(at + 1);
        final len = u16(at + 5);
        if (off + len > _running.length || _written + len > _size) {
          return false;
        }
        copyFromBase(off, len);
        at += 7;
      } else if (tok == 0xFE) {
        if (plain.length - at < 8) return false;
        final off = u32(at + 1);
        final tlen = u16(at + 5);
        final rc = plain[at + 7];
        if (off + tlen > _running.length || _written + tlen > _size) {
          return false;
        }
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
          _staging!.setRange(_written, _written + len,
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
        _staging!.setRange(
            _written, _written + len, plain.sublist(at + 3, at + 3 + len));
        _written += len;
        at += 3 + len;
      } else {
        return false;
      }
    }
    return true;
  }

  Uint8List _handleStatusRequest() {
    final body = <int>[
      otaWireVersion,
      ..._le32(_targetIdForTest),
      ..._le32(0x200000),
      ..._le16(173),
      ..._le32(otaFeatDelta |
          otaFeatApply |
          otaFeatStagedHash |
          otaFeatStatus |
          otaFeatPing |
          (advertiseStream ? otaFeatStream : 0)),
      ..._padded32(utf8.encode(_nodeVersion)),
      ...Uint8List(32),
      ..._le32(_sessionId), // zero until OP_START
      _ready ? otaStateReady : (_stagingArmed ? otaStateStaging : otaStateIdle),
      _error,
      ..._le32(_size),
      ..._le32(_written),
      ..._le16(_expect),
      statusCodecs,
      0,
      0, // no extension TLVs
    ];
    return buildOp(otaOpStatusReport, body: body);
  }

  Uint8List? _handleStagedHash(Uint8List req) {
    if (req.isEmpty || _staging == null) return null;
    stagedHashQueries++;
    final count = req[0];
    // A four-range report is too large for the companion's radio payload once
    // its tag/public-key prefix is added, so it never arrives.
    if (count == 0 || count > 2 || req.length != 1 + 8 * count) return null;
    final out = <int>[..._le32(_written), count];
    for (var i = 0; i < count; i++) {
      final off = _le32At(req, 1 + i * 8);
      final len = _le32At(req, 5 + i * 8);
      out.addAll(_le32(off));
      // Match the firmware: one range is at most 32 KB and 4-byte aligned.
      if (len == 0 || len > 32768 || (len & 3) != 0 || off + len > _written) {
        out.add(1);
        out.addAll(List<int>.filled(32, 0));
      } else {
        out.add(0);
        out.addAll(sha256.convert(_staging!.sublist(off, off + len)).bytes);
      }
    }
    return buildOp(otaOpStagedHashReport, body: out);
  }

  static int _le32At(List<int> p, int at) =>
      p[at] | (p[at + 1] << 8) | (p[at + 2] << 16) | (p[at + 3] << 24);

  static List<int> _le16(int v) => [v & 0xFF, (v >> 8) & 0xFF];

  static List<int> _le32(int v) =>
      [v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF, (v >> 24) & 0xFF];

  static List<int> _padded32(List<int> bytes) {
    final out = Uint8List(32);
    out.setRange(0, bytes.length > 32 ? 32 : bytes.length, bytes);
    return out;
  }

  static const int _targetIdForTest = 0x9F19BCD1; // Xiao_S3_WIO_repeater

  List<Uint8List> _handleOtaFrame(Uint8List frame) {
    final body = unwrapFrame(frame);
    if (body == null) return const [];
    final op = body[2];

    if (op == otaOpInfo) return infoSilent ? const [] : [_handleInfoRequest()];
    if (op == otaOpStatus) return [_handleStatusRequest()];
    if (op == otaOpPing) {
      if (pingSilent) return const [];
      return [buildOp(otaOpPingReport, body: body.sublist(3))];
    }
    if (op == otaOpBlockHash) {
      if (blockHashSilent) return const [];
      // Metadata query only (count=0), for the Tier 0 comparison's first
      // exchange. Range queries are not implemented by this fake.
      final req = body.sublist(3);
      if (req.isEmpty || req[0] != 0) return const [];
      final out = <int>[
        ..._le32(_running.length),
        0, // count: metadata
        0, // segCount
        ...List<int>.filled(48, 0),
        ...sha256.convert(_running).bytes,
      ];
      return [buildOp(otaOpBlockHashReport, body: out)];
    }
    if (op == otaOpStagedHash) {
      final report = _handleStagedHash(body.sublist(3));
      return report == null ? const [] : [report];
    }

    if (op == otaOpAsk) {
      if (!_stagingArmed) return const [];
      asks++;
      _maybeDropLink(dropLinkAfterAsks != null && asks >= dropLinkAfterAsks!);
      return [
        buildOp(otaOpReport, body: [_expect & 0xFF, (_expect >> 8) & 0xFF])
      ];
    }

    if (op == otaOpStart) {
      if (body.length < 5 + 44 || body[3] != 0) return const [];
      final bd = ByteData.sublistView(body, 5);
      final size = bd.getUint32(0, Endian.little);
      final sha = body.sublist(9, 41);
      final targetId = bd.getUint32(36, Endian.little);
      final token = bd.getUint32(40, Endian.big);
      if (targetId != targetIdForEnvironment('Xiao_S3_WIO_repeater')) {
        return const [];
      }
      if (!_armValid ||
          token != _armToken ||
          size != _armSize ||
          !_bytesEqual(sha, _armSha)) {
        return const []; // rejected, silently dropped like the firmware
      }
      _armValid = false;
      _sessionId = 0x5EED1234;
      _staging = Uint8List(size);
      _written = 0;
      _size = size;
      _expectedSha = List<int>.from(sha);
      _expect = 1;
      _ready = false;
      return const [];
    }

    if (!_stagingArmed) return const [];
    final seq = body[3] | (body[4] << 8);
    if (seq != _expect) return const [];

    if (op == otaOpLiteral) {
      final len = body[5] | (body[6] << 8);
      if (_staging == null) return const [];
      if (body.length < 7 + len || _written + len > _size) return const [];
      _staging!.setRange(_written, _written + len, body.sublist(7, 7 + len));
      _written += len;
      _expect++;
      return const [];
    }
    if (op == otaOpCopy) {
      final bd = ByteData.sublistView(body, 5);
      final baseOffset = bd.getUint32(0, Endian.little);
      final len = bd.getUint16(4, Endian.little);
      if (_staging == null) return const [];
      if (baseOffset + len > _running.length || _written + len > _size) {
        return const [];
      }
      _staging!.setRange(_written, _written + len,
          _running.sublist(baseOffset, baseOffset + len));
      _written += len;
      _expect++;
      return const [];
    }
    if (op == otaOpLiteralZ) {
      final orig = body[5] | (body[6] << 8) | (body[7] << 16) | (body[8] << 24);
      final flags = body[11];
      final data = body.sublist(12);
      literalZChunks++;
      if (data.length > maxLiteralZData) maxLiteralZData = data.length;
      if ((flags & otaLzStart) != 0) {
        _lzParts.clear();
        _lzOrig = orig;
      }
      _lzParts.addAll(data);
      _expect++;
      if ((flags & otaLzEnd) != 0) {
        final plain = ZLibCodec(raw: true).decode(_lzParts);
        _lzParts.clear();
        if (plain.length != _lzOrig || _written + plain.length > _size) {
          _error = 9;
          _written = 0;
          _expect = 1;
        } else {
          _staging!.setRange(_written, _written + plain.length, plain);
          _written += plain.length;
        }
      }
      return const [];
    }
    if (op == otaOpStreamChunk) {
      streamChunks++;
      final orig = body[5] | (body[6] << 8) | (body[7] << 16) | (body[8] << 24);
      final flags = body[11];
      if ((flags & otaLzStart) != 0) {
        _streamParts.clear();
        _streamOrig = orig;
      }
      _streamParts.addAll(body.sublist(12));
      _expect++;
      if ((flags & otaLzEnd) != 0) {
        final plain = ZLibCodec(raw: true).decode(_streamParts);
        _streamParts.clear();
        if (plain.length != _streamOrig || !_applyStreamTokens(plain)) {
          _error = 9;
          _written = 0;
          _expect = 1;
        }
      }
      return const [];
    }
    if (op == otaOpEnd) {
      if (_staging == null) return const [];
      final digest = sha256.convert(_staging!.sublist(0, _written)).bytes;
      _ready = _bytesEqual(digest, _expectedSha);
      if (!_ready) {
        _error = 4;
        // Like the firmware's abortStaging: the write offset and watermark
        // reset. (The real node also goes silent on asks in Error; this
        // fake keeps answering so tests terminate on the resend-rounds
        // limit instead of the ask timeout.)
        _written = 0;
        _expect = 1;
      } else {
        // The firmware advances the watermark after OP_END too
        // (`if (_state != State::Error) _expect++;`).
        _expect++;
      }
      return const [];
    }
    return const [];
  }

  bool get _stagingArmed => _staging != null;

  static bool _bytesEqual(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

/// An app wired to [fake] for a fresh transfer of a 210-byte image sent as
/// twenty-one 10-byte literal ops (plus OP_END), so a 16-op window completes
/// and reports a watermark before the link-drop seams fire. The companion
/// is put on a wide preset first, so the derived pacing stays in
/// milliseconds instead of about a second per op.
Future<({AppState app, Directory dir, Uint8List image, LibraryEntry entry})>
    _contactLossApp(_FakeCompanion fake,
        {CompanionClient Function(RadioLink link, AppState app)?
            clientFactory}) async {
  const env = 'Xiao_S3_WIO_repeater';
  await fake.link.setRadioParams(const RadioParams(
    frequencyHz: 910525000,
    bandwidthHz: 500000,
    spreadingFactor: 7,
    codingRate: 5,
  ));
  final image =
      Uint8List.fromList(List<int>.generate(210, (i) => (i * 7 + 3) & 0xFF));
  final dir = await Directory.systemTemp.createTemp('contact_loss_pause_test');
  final app = AppState();
  app.resumeStore = ResumeStore(File('${dir.path}/ota_resume.bin'));
  final lib = FakeLibrary();
  app.library = lib;
  app.tcpLinkFactory = (_, __) => fake.link;
  if (clientFactory != null) {
    app.clientFactory = (link) => clientFactory(link, app);
  }
  await app.connectTcp(host: 'unused', port: 0);
  final entry = lib.addImage(image, env: env, version: 'v1.18.0-r4');
  app.libraryEntries = await lib.list();
  // A direct zero-hop route: these scenarios are written around a full
  // first window, which the slow start for flooded/slow timing would
  // otherwise shrink.
  fake.target
    ..outPathLen = 0
    ..outPath = Uint8List(0);
  app.selectTarget(fake.target);
  await app.probe();
  await app.selectLibraryEntryForUpdate(entry);
  app.comparisonFactory = (img) async => remoteDiff(
        ops: [
          for (var off = 0; off < img.length; off += 10)
            LiteralOp(Uint8List.sublistView(
                img, off, off + 10 > img.length ? img.length : off + 10)),
        ],
        literalBytes: img.length,
      );
  return (app: app, dir: dir, image: image, entry: entry);
}

void main() {
  late _FakeCompanion fake;
  late UpdateFlow flow;

  setUp(() async {
    fake = _FakeCompanion();
    await fake.boot();
    flow = UpdateFlow(client: CompanionClient(fake.link), link: fake.link);
  });

  test('apply and rollback tolerate a lost reply from the reboot', () async {
    final rebootClient = _RebootReplyLostClient(fake.link);
    final rebootFlow = UpdateFlow(client: rebootClient, link: fake.link);
    await expectLater(rebootFlow.apply(fake.target), completes);
    await expectLater(rebootFlow.rollback(fake.target), completes);
  });

  test('apply reports whether the node acknowledged it', () async {
    const env = 'Xiao_S3_WIO_repeater';
    final lost = _RebootReplyLostClient(fake.link);
    final lostFlow = UpdateFlow(client: lost, link: fake.link);
    expect(await lostFlow.apply(fake.target), isFalse);

    final image = _FakeCompanion._pattern(0x77, 120);
    final stage = await flow.stage(fake.target, image, version: 'v1.18.0-r4');
    await flow.transfer(
      target: fake.target,
      contract: OtaStartContract(
        imageSize: image.length,
        imageSha256: Uint8List.fromList(sha256.convert(image).bytes),
        targetId: targetIdForEnvironment(env),
        token: stage.token,
      ),
      ops: computeDelta(Uint8List(0), image).ops,
      route: OtaRoute.zeroHop(),
      windowSize: 4,
      opSpacing: Duration.zero,
    );
    expect(await flow.apply(fake.target), isTrue);
  });

  test('awaitApplyOutcome reads the staged slot and the running hash',
      () async {
    const size = 100;
    final image = _FakeCompanion._pattern(0x88, size);
    final expected = Uint8List.fromList(sha256.convert(image).bytes);
    fake.setRunningForTest(Uint8List.fromList(List<int>.filled(size, 7)));
    fake.forceReady();
    expect(
        await flow.awaitApplyOutcome(fake.target, 'password', 'v',
            expectedImageSha256: expected, expectedSize: size),
        ApplyOutcome.stagedNotApplied);

    fake.setRunningForTest(image);
    expect(
        await flow.awaitApplyOutcome(fake.target, 'password', 'v',
            expectedImageSha256: expected, expectedSize: size),
        ApplyOutcome.verified);
  });

  test('awaitApplyOutcome does not act on a single stale ready reply',
      () async {
    // Regression: a status reply generated before the apply reboot (state
    // ready, old running hash) can arrive late and be consumed by the
    // post-reboot poll. Acting on that one reply made the recovery retry
    // re-apply a node that had already booted the new image, and reported
    // the update as failed. The verdict must be confirmed by a fresh read.
    const size = 100;
    final image = _FakeCompanion._pattern(0x88, size);
    final expected = Uint8List.fromList(sha256.convert(image).bytes);
    final oldRunning = Uint8List.fromList(List<int>.filled(size, 7));
    fake.setRunningForTest(oldRunning);
    final oldSha16 = sha256
        .convert(oldRunning)
        .bytes
        .sublist(0, 8)
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    fake.statusReplyQueue.add(
        'running=v1.17.0 sha=$oldSha16 state=ready size=$size off=$size err=0');
    expect(
        await flow.awaitApplyOutcome(fake.target, 'password', 'v9.9.9-nope',
            expectedImageSha256: expected, expectedSize: size),
        ApplyOutcome.rolledBack);
  });

  test('awaitApplyOutcome returns a confirmed verified read immediately',
      () async {
    // A stale ready reply followed by a fresh status carrying the new
    // image's hash is proof of success; the confirmation read must not be
    // discarded into the version-string fallback (and a short deadline
    // must not leave the outcome unknown).
    const size = 100;
    final image = _FakeCompanion._pattern(0x88, size);
    final expected = Uint8List.fromList(sha256.convert(image).bytes);
    final oldRunning = Uint8List.fromList(List<int>.filled(size, 7));
    final oldSha16 = sha256
        .convert(oldRunning)
        .bytes
        .sublist(0, 8)
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    fake.setRunningForTest(image);
    fake.statusReplyQueue.add(
        'running=v1.17.0 sha=$oldSha16 state=ready size=$size off=$size err=0');
    expect(
      await flow.awaitApplyOutcome(
        fake.target,
        'password',
        'v9.9.9-nope',
        expectedImageSha256: expected,
        expectedSize: size,
        timeout: const Duration(milliseconds: 200),
        interval: const Duration(seconds: 3),
      ),
      ApplyOutcome.verified,
    );
  });

  test(
      'awaitApplyOutcome disagreement is not settled by a loose version '
      'substring', () async {
    // Stale ready reply, then a fresh status on the old image: the two
    // verdicts disagree, so the poll must continue. Falling through to
    // "version contains expectedVersion" reported a rolled-back node as
    // verified when the old version string was a superset (v1.17.0-r4 vs
    // v1.17.0).
    const size = 100;
    final image = _FakeCompanion._pattern(0x88, size);
    final expected = Uint8List.fromList(sha256.convert(image).bytes);
    final oldRunning = Uint8List.fromList(List<int>.filled(size, 7));
    fake.setRunningForTest(oldRunning);
    final oldSha16 = sha256
        .convert(oldRunning)
        .bytes
        .sublist(0, 8)
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    fake.statusReplyQueue.add(
        'running=v1.17.0 sha=$oldSha16 state=ready size=$size off=$size err=0');
    expect(
      await flow.awaitApplyOutcome(
        fake.target,
        'password',
        'v1.17', // substring of the old node's v1.17.0
        expectedImageSha256: expected,
        expectedSize: size,
        timeout: const Duration(milliseconds: 500),
        interval: const Duration(milliseconds: 10),
      ),
      ApplyOutcome.rolledBack,
    );
  });

  test('probe logs in and parses ota status', () async {
    final status = await flow.probe(fake.target, 'hunter2');
    expect(status, isNotNull);
    expect(status!.running, 'v1.17.0');
    expect(status.state, OtaPhase.idle);
    expect(status.ok, isTrue);
  });

  test('nextExpected reads the node watermark after a reconnect', () async {
    fake.forceStaging();
    expect(await flow.nextExpected(fake.target), 5086);
  });

  test('nextExpected returns null when the node has no live staging', () async {
    expect(await flow.nextExpected(fake.target), isNull);
  });

  test('stage refuses a board that does not match the image', () async {
    const env = 'Xiao_S3_WIO_repeater';
    fake.infoTargetOverride = 0xDEADBEEF; // node is a "different board"
    final image = Uint8List.fromList(_FakeCompanion._pattern(0x5C, 32));
    await expectLater(
      flow.stage(fake.target, image,
          version: 'v1.18.0-r4', expectedTargetId: targetIdForEnvironment(env)),
      throwsA(isA<UpdateFlowException>()),
    );
    // The node was never asked to arm anything.
    final status = await flow.probe(fake.target, 'hunter2');
    expect(status!.state, OtaPhase.idle);
  });

  test('stage proceeds when the node does not answer OP_INFO (old firmware)',
      () async {
    const env = 'Xiao_S3_WIO_repeater';
    fake.infoSilent = true;
    final image = Uint8List.fromList(_FakeCompanion._pattern(0x5C, 32));
    final stage = await flow.stage(fake.target, image,
        version: 'v1.18.0-r4', expectedTargetId: targetIdForEnvironment(env));
    expect(stage.size, image.length);
  });

  test('stage tells the operator to seed a node with no OTA slot', () async {
    const env = 'Xiao_S3_WIO_repeater';
    fake.infoSlotSize = 0;
    final image = Uint8List.fromList(_FakeCompanion._pattern(0x5C, 32));
    await expectLater(
      flow.stage(fake.target, image,
          version: 'v1.18.0-r4', expectedTargetId: targetIdForEnvironment(env)),
      throwsA(isA<UpdateFlowException>()
          .having((e) => e.message, 'message', contains('no OTA update slot'))),
    );
  });

  test('stage refuses an image larger than the reported slot', () async {
    const env = 'Xiao_S3_WIO_repeater';
    fake.infoSlotSize = 16;
    final image = Uint8List.fromList(_FakeCompanion._pattern(0x5C, 32));
    await expectLater(
      flow.stage(fake.target, image,
          version: 'v1.18.0-r4', expectedTargetId: targetIdForEnvironment(env)),
      throwsA(isA<UpdateFlowException>()
          .having((e) => e.message, 'message', contains('larger than'))),
    );
  });

  test('awaitReady names the seed for an unsupported node', () async {
    fake.reportUnsupported = true;
    await expectLater(
      flow.awaitReady(fake.target,
          timeout: const Duration(milliseconds: 100),
          interval: const Duration(milliseconds: 5)),
      throwsA(isA<UpdateFlowException>()
          .having((e) => e.message, 'message', contains('Stage0 seed'))),
    );
  });

  test('stage with a matching board reports the parsed arm', () async {
    const env = 'Xiao_S3_WIO_repeater';
    final image = Uint8List.fromList(_FakeCompanion._pattern(0x5C, 32));
    final stage = await flow.stage(fake.target, image,
        version: 'v1.18.0-r4', expectedTargetId: targetIdForEnvironment(env));
    expect(stage.size, image.length);
    expect(stage.token, isNonZero);
  });

  test('pacing is derived from the radio and never below the floor', () async {
    const env = 'Xiao_S3_WIO_repeater';
    final image = Uint8List.fromList(_FakeCompanion._pattern(0x5C, 600));
    fake.setRunningForTest(image);
    final stage = await flow.stage(fake.target, image, version: 'v1.18.0-r4');
    final ops = computeDelta(Uint8List(0), image).ops;
    final sw = Stopwatch()..start();
    // No opSpacing override: the flow asks the link for radio params and paces
    // to a full-size packet's airtime (plus a commit margin), min 250 ms.
    await flow.transfer(
      target: fake.target,
      contract: OtaStartContract(
        imageSize: image.length,
        imageSha256: Uint8List.fromList(sha256.convert(image).bytes),
        targetId: targetIdForEnvironment(env),
        token: stage.token,
      ),
      ops: ops,
      route: OtaRoute.zeroHop(),
      windowSize: 4,
    );
    sw.stop();
    expect(fake.stagedImage, image);
    // Real pacing applied: the transfer cannot be instant.
    expect(sw.elapsedMilliseconds, greaterThan(200));
  });

  group('effective pacing duty', () {
    const companionFullDuty =
        TuningParams(rxDelayBaseMs: 0, airtimeFactorMs: 0);

    test('zero-hop, node at 10% duty', () {
      expect(
        effectivePacingDutyCycle(companionFullDuty,
            nodeDutyCycle: 0.1, zeroHop: true),
        closeTo(0.1, 1e-9),
      );
    });

    test('zero-hop, node duty unknown keeps the companion duty', () {
      expect(
        effectivePacingDutyCycle(companionFullDuty, zeroHop: true),
        1.0,
      );
    });

    test('multi-hop, node duty unknown keeps the relay cap', () {
      expect(
        effectivePacingDutyCycle(companionFullDuty, zeroHop: false),
        0.5,
      );
    });

    test('multi-hop, node at 10% duty wins over the relay cap', () {
      expect(
        effectivePacingDutyCycle(companionFullDuty,
            nodeDutyCycle: 0.1, zeroHop: false),
        closeTo(0.1, 1e-9),
      );
    });

    test('multi-hop, node at full duty keeps the relay cap', () {
      expect(
        effectivePacingDutyCycle(companionFullDuty,
            nodeDutyCycle: 1.0, zeroHop: false),
        0.5,
      );
    });
  });

  test('policyIsZeroHop reads the route, then the stored contact path', () {
    Contact contact(int outPathLen, List<int> outPath) => Contact(
          publicKey: Uint8List(32),
          outPathLen: outPathLen,
          outPath: outPath,
        );
    expect(policyIsZeroHop(contact(-1, []), OtaRoute.zeroHop()), isTrue);
    expect(policyIsZeroHop(contact(-1, []), OtaRoute.parsePathList('c0ff')),
        isFalse);
    expect(policyIsZeroHop(contact(0, []), null), isTrue);
    expect(policyIsZeroHop(contact(-1, []), null), isFalse);
    expect(
        policyIsZeroHop(
            contact(PathUtils.encodePathLen(1, 2), [170, 187]), null),
        isFalse);
    expect(policyIsZeroHop(contact(PathUtils.encodePathLen(2, 0), []), null),
        isTrue);
  });

  test('parseNodeDutyCycle reads the get dutycycle reply', () {
    expect(parseNodeDutyCycle('> 10.0%'), 0.1);
    expect(parseNodeDutyCycle('> 40.0%'), 0.4);
    expect(parseNodeDutyCycle('> 100.0%'), 1.0);
    expect(parseNodeDutyCycle('> 1.0%'), 0.01);
    expect(parseNodeDutyCycle('Err - unknown command'), isNull);
    expect(parseNodeDutyCycle('> 0.0%'), isNull);
    expect(parseNodeDutyCycle('> 101%'), isNull);
    expect(parseNodeDutyCycle(null), isNull);
    expect(parseNodeDutyCycle('>'), isNull);
  });

  test('a manual route transfer derives 1-hop timing', () async {
    const env = 'Xiao_S3_WIO_repeater';
    final image = Uint8List.fromList(_FakeCompanion._pattern(0x5C, 120));
    fake.setRunningForTest(image);
    final stage = await flow.stage(fake.target, image, version: 'v1.18.0-r4');
    await flow.transfer(
      target: fake.target,
      contract: OtaStartContract(
        imageSize: image.length,
        imageSha256: Uint8List.fromList(sha256.convert(image).bytes),
        targetId: targetIdForEnvironment(env),
        token: stage.token,
      ),
      ops: computeDelta(Uint8List(0), image).ops,
      route: OtaRoute.parsePathList('c0'),
      windowSize: 4,
      opSpacing: Duration.zero,
    );
    expect(fake.stagedImage, image);
  });

  test('a manual route wins over a stale zero-hop timing', () async {
    const env = 'Xiao_S3_WIO_repeater';
    final image = Uint8List.fromList(_FakeCompanion._pattern(0x5C, 120));
    fake.setRunningForTest(image);
    final stage = await flow.stage(fake.target, image, version: 'v1.18.0-r4');
    await flow.transfer(
      target: fake.target,
      contract: OtaStartContract(
        imageSize: image.length,
        imageSha256: Uint8List.fromList(sha256.convert(image).bytes),
        targetId: targetIdForEnvironment(env),
        token: stage.token,
      ),
      ops: computeDelta(Uint8List(0), image).ops,
      route: OtaRoute.parsePathList('c0'),
      windowSize: 4,
      opSpacing: Duration.zero,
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
    expect(fake.stagedImage, image);
  });

  test('full pipeline: stage → transfer → ready → apply → verify', () async {
    const env = 'Xiao_S3_WIO_repeater';
    final baseImage = _FakeCompanion._pattern(0x22, 8192);
    final image = Uint8List.fromList(baseImage);
    for (var i = 0; i < 100; i++) {
      image[(i * 7919) % image.length] ^= 0x5A;
    }
    fake.setRunningForTest(baseImage);

    // Stage through the real CLI path — the reply arms the fake node.
    final stage = await flow.stage(fake.target, image, version: 'v1.18.0-r4');
    expect(stage.token, 0xDEADBEEF);

    final ops = computeDelta(baseImage, image).ops;
    final result = await flow.transfer(
      target: fake.target,
      contract: OtaStartContract(
        imageSize: image.length,
        imageSha256: Uint8List.fromList(sha256.convert(image).bytes),
        targetId: targetIdForEnvironment(env),
        token: stage.token,
      ),
      ops: ops,
      route: OtaRoute.zeroHop(),
      windowSize: 4,
      opSpacing: Duration.zero, // tests are not paced to a radio
    );
    expect(result.packetsSent, greaterThan(0));
    expect(fake.stagedImage, image);

    final ready = await flow.awaitReady(fake.target);
    expect(ready.state, OtaPhase.ready);

    await flow.apply(fake.target);
    expect(fake.nodeVersion, contains('v1.18.0-r4'));

    final verified =
        await flow.awaitVersion(fake.target, 'hunter2', 'v1.18.0-r4');
    expect(verified, isTrue);
  });

  group('awaitVersion', () {
    test('accepts a rebooted image whose version stamp did not change',
        () async {
      // A same-commit rebuild boots with a stamp identical to the image
      // it replaces — the string proves nothing. Only the running image's
      // SHA-256 can vouch for it.
      const env = 'Xiao_S3_WIO_repeater';
      final image = Uint8List.fromList(
          List<int>.generate(600, (i) => (i * 3 + 7) & 0xFF));
      final stage = await flow.stage(fake.target, image, version: 'v1.18.0-r4');

      final ops = computeDelta(Uint8List(0), image).ops;
      final imageSha = Uint8List.fromList(sha256.convert(image).bytes);
      await flow.transfer(
        target: fake.target,
        contract: OtaStartContract(
          imageSize: image.length,
          imageSha256: imageSha,
          targetId: targetIdForEnvironment(env),
          token: stage.token,
        ),
        ops: ops,
        route: OtaRoute.zeroHop(),
        windowSize: 4,
        opSpacing: Duration.zero,
      );
      await flow.awaitReady(fake.target,
          interval: const Duration(milliseconds: 5));
      await flow.apply(fake.target);

      // A string that shares nothing with the applied stamp — only the
      // hash path can succeed.
      final ok = await flow.awaitVersion(
        fake.target,
        'hunter2',
        'a-stamp-that-matches-nothing',
        expectedImageSha256: Uint8List.fromList(sha256.convert(image).bytes),
        timeout: const Duration(seconds: 2),
        interval: const Duration(milliseconds: 20),
      );
      expect(ok, isTrue);
    });

    test('falls back to the version stamp when the running sha mismatches',
        () async {
      const env = 'Xiao_S3_WIO_repeater';
      final image = Uint8List.fromList(
          List<int>.generate(300, (i) => (i * 5 + 1) & 0xFF));
      final stage = await flow.stage(fake.target, image, version: 'v1.18.0-r4');
      final ops = computeDelta(Uint8List(0), image).ops;
      final imageSha = Uint8List.fromList(sha256.convert(image).bytes);
      await flow.transfer(
        target: fake.target,
        contract: OtaStartContract(
          imageSize: image.length,
          imageSha256: imageSha,
          targetId: targetIdForEnvironment(env),
          token: stage.token,
        ),
        ops: ops,
        route: OtaRoute.zeroHop(),
        windowSize: 4,
        opSpacing: Duration.zero,
      );
      await flow.awaitReady(fake.target,
          interval: const Duration(milliseconds: 5));
      await flow.apply(fake.target);

      // sha256 of a DIFFERENT image must still report true via the string.
      final other = Uint8List.fromList(List<int>.generate(32, (i) => 1));
      final ok = await flow.awaitVersion(
        fake.target,
        'hunter2',
        'v1.18.0-r4',
        expectedImageSha256: Uint8List.fromList(sha256.convert(other).bytes),
        timeout: const Duration(seconds: 2),
        interval: const Duration(milliseconds: 20),
      );
      expect(ok, isTrue);
    });

    test('falls back to the version stamp when status is unparseable',
        () async {
      fake.garbageStatusReads = 1 << 30;
      final ok = await flow.awaitVersion(
        fake.target,
        'hunter2',
        'v1.17.0', // the fake node's boot stamp
        expectedImageSha256: Uint8List(32),
        timeout: const Duration(seconds: 2),
        interval: const Duration(milliseconds: 20),
      );
      expect(ok, isTrue);
    });
  });

  test('awaitReady polls through a delayed ready after the SHA gate', () async {
    const env = 'Xiao_S3_WIO_repeater';
    final image =
        Uint8List.fromList(List<int>.generate(600, (i) => (i * 3 + 7) & 0xFF));

    final stage = await flow.stage(fake.target, image, version: 'v1.18.0-r4');
    final ops = computeDelta(Uint8List(0), image).ops;
    final imageSha = Uint8List.fromList(sha256.convert(image).bytes);
    await flow.transfer(
      target: fake.target,
      contract: OtaStartContract(
        imageSize: image.length,
        imageSha256: imageSha,
        targetId: targetIdForEnvironment(env),
        token: stage.token,
      ),
      ops: ops,
      route: OtaRoute.zeroHop(),
      windowSize: 4,
      opSpacing: Duration.zero,
    );

    // The node needs two polls to finish the verify before reporting ready.
    fake.readyPollsDelay = 2;
    final ready = await flow.awaitReady(fake.target,
        interval: const Duration(milliseconds: 5));
    expect(ready.state, OtaPhase.ready);
  });

  test('awaitReady gives up when the node never reports ready', () async {
    const env = 'Xiao_S3_WIO_repeater';
    final image =
        Uint8List.fromList(List<int>.generate(600, (i) => (i * 3 + 7) & 0xFF));

    final stage = await flow.stage(fake.target, image, version: 'v1.18.0-r4');
    final ops = computeDelta(Uint8List(0), image).ops;
    final imageSha = Uint8List.fromList(sha256.convert(image).bytes);
    await flow.transfer(
      target: fake.target,
      contract: OtaStartContract(
        imageSize: image.length,
        imageSha256: imageSha,
        targetId: targetIdForEnvironment(env),
        token: stage.token,
      ),
      ops: ops,
      route: OtaRoute.zeroHop(),
      windowSize: 4,
      opSpacing: Duration.zero,
    );

    // Keep status in staging forever by refusing every ready flip; the
    // deadline must trip.
    fake.readyPollsDelay = 1 << 30;
    await expectLater(
      flow.awaitReady(fake.target,
          timeout: const Duration(milliseconds: 100),
          interval: const Duration(milliseconds: 5)),
      throwsA(isA<UpdateFlowException>()
          .having((e) => e.message, 'message', contains('did not finish'))),
    );
  });

  test('awaitReady gives up when ota status never parses', () async {
    const env = 'Xiao_S3_WIO_repeater';
    final image =
        Uint8List.fromList(List<int>.generate(300, (i) => (i * 5 + 1) & 0xFF));

    final stage = await flow.stage(fake.target, image, version: 'v1.18.0-r4');
    final ops = computeDelta(Uint8List(0), image).ops;
    final imageSha = Uint8List.fromList(sha256.convert(image).bytes);
    await flow.transfer(
      target: fake.target,
      contract: OtaStartContract(
        imageSize: image.length,
        imageSha256: imageSha,
        targetId: targetIdForEnvironment(env),
        token: stage.token,
      ),
      ops: ops,
      route: OtaRoute.zeroHop(),
      windowSize: 4,
      opSpacing: Duration.zero,
    );

    fake.garbageStatusReads = 1 << 30;
    await expectLater(
      flow.awaitReady(fake.target,
          timeout: const Duration(milliseconds: 100),
          interval: const Duration(milliseconds: 5)),
      throwsA(isA<UpdateFlowException>()
          .having((e) => e.message, 'message', contains('unparseable'))),
    );
  });

  group('clearStaleStaging', () {
    test('returns idle and does not abort a clean node', () async {
      expect(await flow.clearStaleStaging(fake.target), OtaPhase.idle);
      expect(fake.abortCount, 0);
    });

    test('clears a stranded partial staging', () async {
      fake.forceStaging(size: 1452512, off: 933485);
      final messages = <String>[];
      final loggingFlow = UpdateFlow(
          client: CompanionClient(fake.link),
          link: fake.link,
          onLog: messages.add);

      expect(
          await loggingFlow.clearStaleStaging(fake.target), OtaPhase.staging);
      expect(fake.abortCount, 1);
      expect(fake.isStaging, isFalse);
      expect(messages.single, contains('933485'));
    });

    test('clears a verified staging never applied', () async {
      fake.forceReady();
      expect(await flow.clearStaleStaging(fake.target), OtaPhase.ready);
      expect(fake.abortCount, 1);
      expect(fake.isStaging, isFalse);
    });

    test('leaves an errored node alone; the arm resets it', () async {
      const env = 'Xiao_S3_WIO_repeater';
      final wrongImage =
          Uint8List.fromList(List<int>.generate(120, (i) => 0xAA));
      final image = Uint8List.fromList(List<int>.generate(120, (i) => i));
      final stage =
          await flow.stage(fake.target, wrongImage, version: 'v1.18.0-r4');

      final ops = computeDelta(Uint8List(0), image).ops;
      final imageSha = Uint8List.fromList(sha256.convert(wrongImage).bytes);
      // The END digest cannot match, so the node errors and its watermark
      // never reaches the END-applied value: the transfer ends stalled with
      // the node left in its error state for the assertion below.
      await expectLater(
        flow.transfer(
          target: fake.target,
          contract: OtaStartContract(
            imageSize: image.length,
            imageSha256: imageSha,
            targetId: targetIdForEnvironment(env),
            token: stage.token,
          ),
          ops: ops,
          route: OtaRoute.zeroHop(),
          windowSize: 4,
          opSpacing: Duration.zero,
        ),
        throwsA(isA<OtaTransferException>()),
      );

      expect(await flow.clearStaleStaging(fake.target), OtaPhase.error);
      expect(fake.abortCount, 0);
    });

    test('returns null for an unparseable status', () async {
      fake.garbageStatusReads = 1 << 30;
      expect(await flow.clearStaleStaging(fake.target), isNull);
      expect(fake.abortCount, 0);
    });

    test('returns null when the CLI call fails', () async {
      fake.statusCommandThrows = true;
      expect(await flow.clearStaleStaging(fake.target), isNull);
      expect(fake.abortCount, 0);
    });

    test('stage clears a stranded staging before arming', () async {
      fake.forceStaging(size: 1452512, off: 933485);
      final image = Uint8List.fromList(List<int>.generate(60, (i) => i));
      final stage = await flow.stage(fake.target, image, version: 'v1.18.0-r4');
      expect(fake.abortCount, 1);
      expect(stage.size, image.length);
      expect(fake.isStaging, isFalse);
    });
  });

  test('awaitReady throws when the staged image fails the SHA gate', () async {
    const env = 'Xiao_S3_WIO_repeater';
    final image =
        Uint8List.fromList(List<int>.generate(600, (i) => (i * 3 + 7) & 0xFF));

    // Arm with a DIFFERENT image than what the ops carry — the END digest
    // then cannot match, and the node must report not-ready.
    final wrongImage = Uint8List.fromList(List<int>.generate(600, (i) => 0xAA));
    await flow.stage(fake.target, wrongImage, version: 'v1.18.0-r4');

    // Ops carry `image`: staged bytes != wrongImage → SHA mismatch at END.
    final ops = computeDelta(Uint8List(0), image).ops;
    final imageSha = Uint8List.fromList(sha256.convert(wrongImage).bytes);
    // The transfer itself ends stalled (the errored node's watermark never
    // reaches the END-applied value); the status poll below then reports
    // the SHA gate failure.
    await expectLater(
      flow.transfer(
        target: fake.target,
        contract: OtaStartContract(
          imageSize: image.length,
          imageSha256: imageSha,
          targetId: targetIdForEnvironment(env),
          token: 0xDEADBEEF,
        ),
        ops: ops,
        route: OtaRoute.zeroHop(),
        windowSize: 4,
        opSpacing: Duration.zero, // tests are not paced to a radio
      ),
      throwsA(isA<OtaTransferException>()),
    );
    expect(() => flow.awaitReady(fake.target),
        throwsA(isA<UpdateFlowException>()));
  });

  test('applyAndVerify proves a reboot onto an identically stamped image',
      () async {
    const env = 'Xiao_S3_WIO_repeater';
    final image =
        Uint8List.fromList(List<int>.generate(400, (i) => (i * 7 + 3) & 0xFF));

    // Stage and transfer the image on the node first (as the transfer step
    // would have left it, ready to apply).
    final stage = await flow.stage(fake.target, image, version: 'v1.18.0-r4');
    final ops = computeDelta(Uint8List(0), image).ops;
    final imageSha = Uint8List.fromList(sha256.convert(image).bytes);
    await flow.transfer(
      target: fake.target,
      contract: OtaStartContract(
        imageSize: image.length,
        imageSha256: imageSha,
        targetId: targetIdForEnvironment(env),
        token: stage.token,
      ),
      ops: ops,
      route: OtaRoute.zeroHop(),
      windowSize: 4,
      opSpacing: Duration.zero,
    );

    // Select the image in the app the way the wizard does, then commit.
    // The node's post-apply stamp shares nothing with the selected one —
    // verification has to key off the running image's SHA-256.
    final app = AppState();
    final lib = FakeLibrary();
    app.library = lib;
    app.tcpLinkFactory = (_, __) => fake.link;
    await app.connectTcp(host: 'unused', port: 0);
    app.target = fake.target;
    final entry = lib.addImage(image, env: env, version: 'v1.1.0-rc5');
    await app.selectLibraryEntryForUpdate(entry);

    await app.applyAndVerify(expectedVersion: 'a-stamp-that-matches-nothing');
    expect(app.updatePhase, UpdatePhase.done);
    expect(app.verifyMatched, isTrue);
  });

  test('a lost apply is retried while the verified staging is still ready',
      () async {
    const env = 'Xiao_S3_WIO_repeater';
    final image =
        Uint8List.fromList(List<int>.generate(400, (i) => (i * 7 + 3) & 0xFF));
    final stage = await flow.stage(fake.target, image, version: 'v1.18.0-r4');
    await flow.transfer(
      target: fake.target,
      contract: OtaStartContract(
        imageSize: image.length,
        imageSha256: Uint8List.fromList(sha256.convert(image).bytes),
        targetId: targetIdForEnvironment(env),
        token: stage.token,
      ),
      ops: computeDelta(Uint8List(0), image).ops,
      route: OtaRoute.zeroHop(),
      windowSize: 4,
      opSpacing: Duration.zero,
    );

    late _LostFirstApplyClient flaky;
    final app = AppState();
    final lib = FakeLibrary();
    app.library = lib;
    app.tcpLinkFactory = (_, __) => fake.link;
    app.clientFactory = (link) => flaky = _LostFirstApplyClient(link);
    await app.connectTcp(host: 'unused', port: 0);
    app.target = fake.target;
    final entry = lib.addImage(image, env: env, version: 'v1.1.0');
    await app.selectLibraryEntryForUpdate(entry);

    await app.applyAndVerify(expectedVersion: 'a-stamp-that-matches-nothing');

    expect(flaky.applyCalls, 2);
    expect(app.updatePhase, UpdatePhase.done);
    expect(app.verifyMatched, isTrue);
    expect(app.applyOutcome, ApplyOutcome.verified);
    expect(app.log.any((l) => l.contains('retrying apply')), isTrue);
  });

  test('probe reads the node facts and the capability handshake', () async {
    final app = AppState();
    final lib = FakeLibrary();
    app.library = lib;
    app.tcpLinkFactory = (_, __) => fake.link;
    await app.connectTcp(host: 'unused', port: 0);
    // Board detection maps the node's target id back into the names the app
    // knows, so the environment has to be known to it.
    lib.addImage(Uint8List(16), env: 'Xiao_S3_WIO_repeater', version: 'v1.1.0');
    app.libraryEntries = await lib.list();
    app.selectTarget(fake.target);

    await app.probe();

    expect(app.probeError, isNull);
    expect(app.nodeStatus, isNotNull);
    expect(app.nodeInfo, isNotNull);
    expect(app.nodeInfo!.supportsDelta, isTrue);
    expect(app.detectedBoard, 'Xiao_S3_WIO_repeater');
    // The companion's own preset is adopted as the live mesh when the node
    // does not answer `get radio`.
    expect(app.companionPreset, isNotNull);
    expect(app.livePreset, isNotNull);
    expect(app.probing, isFalse);
  });

  test('probe reads the radio2 preset reported by the node', () async {
    fake.radio2StatusReply = 'on; at=primary; preset=915,125,9,5';
    final app = AppState();
    final lib = FakeLibrary();
    app.library = lib;
    app.tcpLinkFactory = (_, __) => fake.link;
    await app.connectTcp(host: 'unused', port: 0);
    lib.addImage(Uint8List(16), env: 'Xiao_S3_WIO_repeater', version: 'v1.1.0');
    app.libraryEntries = await lib.list();
    app.selectTarget(fake.target);

    await app.probe();

    expect(app.radio2Enabled, isTrue);
    expect(app.radio2Preset, isNotNull);
    expect(app.radio2Preset!.frequencyMhz, 915);
    expect(app.radio2Preset!.bandwidthKhz, 125);
    expect(app.radio2Preset!.spreadingFactor, 9);
    expect(app.radio2Preset!.codingRate, 5);
  });

  test('probe reads the node duty cycle and disconnect clears it', () async {
    fake.dutycycleReply = '> 10.0%';
    final app = AppState();
    final lib = FakeLibrary();
    app.library = lib;
    app.tcpLinkFactory = (_, __) => fake.link;
    await app.connectTcp(host: 'unused', port: 0);
    app.selectTarget(fake.target);

    await app.probe();

    expect(app.probeError, isNull);
    expect(app.nodeDutyCycle, 0.1);

    await app.disconnect();
    expect(app.nodeDutyCycle, isNull);
  });

  test('a refused arm leaves the update failed, not stuck staging', () async {
    final app = AppState();
    final lib = FakeLibrary();
    app.library = lib;
    app.tcpLinkFactory = (_, __) => fake.link;
    await app.connectTcp(host: 'unused', port: 0);
    fake.stageRefused = true;
    app.selectTarget(fake.target);
    await app.probe();
    final entry = lib.addImage(
      Uint8List.fromList(List<int>.generate(300, (i) => i & 0xFF)),
      env: 'Xiao_S3_WIO_repeater',
      version: 'v1.18.0-r4',
    );
    await app.selectLibraryEntryForUpdate(entry);
    // Step 5's comparison must be present before Start can arm anything.
    app.remoteDiff = remoteDiff();

    await expectLater(
      app.runUpdate(version: entry.version),
      throwsA(isA<UpdateFlowException>()),
    );
    // The transfer screen keys its footer off the phase: leaving it at
    // `staging` would show a dead Cancel button forever.
    expect(app.updatePhase, UpdatePhase.failed);
    expect(app.cancelRequested, isFalse);
  });

  test('a fresh transfer reports the transferring phase', () async {
    const env = 'Xiao_S3_WIO_repeater';
    final base = _FakeCompanion._pattern(0x33, 4096);
    final image = Uint8List.fromList(base);
    image[10] ^= 0xFF;
    fake.setRunningForTest(base);
    fake.advertiseNewOps = true;

    final dir = await Directory.systemTemp.createTemp('transfer_phase_test');
    final app = AppState();
    app.resumeStore = ResumeStore(File('${dir.path}/ota_resume.bin'));
    final lib = FakeLibrary();
    app.library = lib;
    app.tcpLinkFactory = (_, __) => fake.link;
    await app.connectTcp(host: 'unused', port: 0);
    final entry = lib.addImage(image, env: env, version: 'v1.18.0-r4');
    app.libraryEntries = await lib.list();
    app.selectTarget(fake.target);
    await app.probe();
    await app.selectLibraryEntryForUpdate(entry);
    // The fake node does not implement the block-hash oracle; supply the
    // same diff the real compare would produce, computed here.
    app.comparisonFactory =
        (img) async => remoteDiff(ops: computeDelta(base, img).ops);

    final phasesWhileSending = <UpdatePhase>{};
    void listener() {
      if (app.progress != null) phasesWhileSending.add(app.updatePhase);
    }

    app.addListener(listener);
    addTearDown(() async {
      app.removeListener(listener);
      await dir.delete(recursive: true);
    });

    await app.runUpdate(version: entry.version);

    // The Transfer step keys off this phase. A fresh update used to stay in
    // staging for the whole send, so the step never showed as active until
    // the update was paused and resumed (which starts in transferring).
    expect(phasesWhileSending, contains(UpdatePhase.transferring));
    expect(app.updatePhase, UpdatePhase.readyToApply);
  });

  test('a live zero-hop transfer is not held to the relay duty cap', () async {
    const env = 'Xiao_S3_WIO_repeater';
    final base = _FakeCompanion._pattern(0x33, 4096);
    final image = Uint8List.fromList(base);
    image[10] ^= 0xFF;
    fake.setRunningForTest(base);
    fake.advertiseNewOps = true;
    // A stored zero-hop DIRECT route: no relay forwards this transfer, so
    // the 50% multi-hop cap must not apply when neither end limits duty
    // (the fake companion tunes duty 100% and answers no `get dutycycle`).
    fake.target
      ..outPathLen = 0
      ..outPath = Uint8List(0);

    final dir = await Directory.systemTemp.createTemp('zero_hop_duty_test');
    final app = AppState();
    app.resumeStore = ResumeStore(File('${dir.path}/ota_resume.bin'));
    final lib = FakeLibrary();
    app.library = lib;
    app.tcpLinkFactory = (_, __) => fake.link;
    await app.connectTcp(host: 'unused', port: 0);
    final entry = lib.addImage(image, env: env, version: 'v1.18.0-r4');
    app.libraryEntries = await lib.list();
    app.selectTarget(fake.target);
    await app.probe();
    await app.selectLibraryEntryForUpdate(entry);
    app.comparisonFactory =
        (img) async => remoteDiff(ops: computeDelta(base, img).ops);
    addTearDown(() async {
      await dir.delete(recursive: true);
    });

    await app.runUpdate(version: entry.version);

    expect(app.updatePhase, UpdatePhase.readyToApply);
    expect(app.log.join('\n'), contains('pacing duty 100%'));
    expect(app.log.join('\n'), isNot(contains('node duty')));
  });

  test('nodeStatus and ping use the structured ops on the live link', () async {
    final link = FakeDeviceLink(snr: 6.0, rssi: -70);
    final target = contact('tower');
    List<int> le16(int v) => [v & 0xFF, (v >> 8) & 0xFF];
    List<int> le32(int v) =>
        [v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF, (v >> 24) & 0xFF];

    link.binaryRequestHandler = (c, req, tag) async {
      final frame = unwrapFrame(Uint8List.fromList(req.sublist(2, 2 + req[1])));
      if (frame == null) return;
      Uint8List? report;
      if (frame[2] == otaOpStatus) {
        report = buildOp(otaOpStatusReport, body: [
          otaWireVersion,
          ...le32(0x9F19BCD1),
          ...le32(0x200000),
          ...le16(173),
          ...le32(
              otaFeatDelta | otaFeatStatus | otaFeatPing | otaFeatStagedHash),
          ...Uint8List(32),
          ...Uint8List(32),
          ...le32(0x12345678), // session id
          otaStateStaging,
          0,
          ...le32(4096),
          ...le32(1024),
          ...le16(7),
          otaCodecDeflate,
          ...le16(0), // no TLVs
        ]);
      } else if (frame[2] == otaOpPing) {
        report = buildOp(otaOpPingReport, body: frame.sublist(3));
      }
      if (report == null) return;
      link.simulatePush(Uint8List.fromList([
        pushCodeBinaryResponse,
        0,
        ...le32(tag),
        ...report,
      ]));
    };

    final flow = UpdateFlow(client: CompanionClient(link), link: link);
    final status = await flow.nodeStatus(target);
    expect(status, isNotNull);
    expect(status!.sessionId, 0x12345678);
    expect(status.nextExpected, 7);
    expect(status.supportsCodec(otaCodecDeflate), isTrue);
    expect(await flow.ping(target), Uint8List.fromList([1, 2, 3, 4]));
  });

  test('the new capability API drives ping, session and codec choices',
      () async {
    const env = 'Xiao_S3_WIO_repeater';
    final base = _FakeCompanion._pattern(0x33, 4096);
    final image = Uint8List.fromList(base);
    image[10] ^= 0xFF;
    fake.setRunningForTest(base);
    fake.advertiseNewOps = true;

    final dir = await Directory.systemTemp.createTemp('new_api_test');
    final app = AppState();
    app.resumeStore = ResumeStore(File('${dir.path}/ota_resume.bin'));
    final lib = FakeLibrary();
    app.library = lib;
    app.tcpLinkFactory = (_, __) => fake.link;
    await app.connectTcp(host: 'unused', port: 0);
    final entry = lib.addImage(image, env: env, version: 'v1.18.0-r4');
    app.libraryEntries = await lib.list();
    app.selectTarget(fake.target);
    await app.probe();
    await app.selectLibraryEntryForUpdate(entry);
    // The fake node does not implement the block-hash oracle; supply the
    // same diff the real compare would produce, computed here.
    app.comparisonFactory =
        (img) async => remoteDiff(ops: computeDelta(base, img).ops);

    await app.runUpdate(version: entry.version);

    expect(app.updatePhase, UpdatePhase.readyToApply);
    expect(app.log.any((line) => line.contains('link check ok')), isTrue);
    expect(app.resumePlan?.sessionId, 0x5EED1234);
    // The staged prefix read back with OP_STAGED_HASH matches the saved image.
    expect(await app.verifyStagedPrefix(fake.target, image.length), isNull);
    // Oversized requests are refused locally without touching the radio.
    expect(await app.verifyStagedPrefix(fake.target, image.length + 1),
        contains('could not be checked'));
    await dir.delete(recursive: true);
  });

  group('Tier 1 local oracle', () {
    Future<({AppState app, Directory dir, Uint8List image})> tier1App({
      required bool withBase,
      bool swapRunningAfterProbe = false,
    }) async {
      const env = 'Xiao_S3_WIO_repeater';
      final base = _FakeCompanion._pattern(0x33, 4096);
      final image = Uint8List.fromList(base);
      image[10] ^= 0xFF;
      image[2000] = 0x42;
      fake.setRunningForTest(base);
      // advertiseNewOps stays false: no OP_STATUS, so no codec is assumed
      // and the planned ops go out raw — and no block-hash bit either, so
      // Tier 0 would refuse to compare at all. Tier 1 must still work:
      // it verifies the base with a fresh OP_INFO, not OP_BLOCK_HASH.
      final dir =
          await Directory.systemTemp.createTemp('tier1_local_oracle_test');
      final app = AppState();
      app.resumeStore = ResumeStore(File('${dir.path}/ota_resume.bin'));
      final lib = FakeLibrary();
      app.library = lib;
      app.tcpLinkFactory = (_, __) => fake.link;
      await app.connectTcp(host: 'unused', port: 0);
      if (withBase) {
        lib.addImage(base, env: env, version: 'v1.18.0-r3');
      }
      final entry = lib.addImage(image, env: env, version: 'v1.18.0-r4');
      app.libraryEntries = await lib.list();
      app.selectTarget(fake.target);
      await app.probe();
      await app.selectLibraryEntryForUpdate(entry);
      if (swapRunningAfterProbe) {
        // The node was reflashed between sign-in and transfer: the fresh
        // OP_INFO SHA no longer matches the base planned against.
        fake.setRunningForTest(_FakeCompanion._pattern(0x99, 4096));
      }
      return (app: app, dir: dir, image: image);
    }

    test('a verified library base plans locally and stages', () async {
      final (app: app, dir: dir, image: image) = await tier1App(withBase: true);
      await app.runUpdate(version: 'v1.18.0-r4');
      expect(app.updatePhase, UpdatePhase.readyToApply);
      expect(app.diffIsLocalPlan, isTrue);
      expect(app.remoteDiff!.copyBytes, greaterThan(0));
      expect(app.log.any((l) => l.contains('local base found')), isTrue);
      expect(fake.stagedImage, image);
      await dir.delete(recursive: true);
    });

    test('a stream-capable node receives stream blocks', () async {
      final (app: app, dir: dir, image: image) = await tier1App(withBase: true);
      // tier1App probes before this: re-probe with stream advertised so the
      // handshake carries the bit (status caps already advertise DEFLATE).
      fake.advertiseStream = true;
      fake.advertiseNewOps = true;
      await app.probe();
      await app.runUpdate(version: 'v1.18.0-r4');
      expect(app.updatePhase, UpdatePhase.readyToApply);
      expect(app.log.any((l) => l.contains('stream encoding:')), isTrue);
      expect(fake.stagedImage, image);
      await dir.delete(recursive: true);
    });

    // Production-firmware profiles: nodes in the field run firmware
    // without stream/SACK/LZ124 (and QSPI nodes without any codec). The
    // app must still update all of them on paths their firmware accepts.
    Future<({AppState app, Directory dir, Uint8List image})> compatApp(
        int codecs) async {
      const env = 'Xiao_S3_WIO_repeater';
      final base = _FakeCompanion._pattern(0x33, 4096);
      final image = Uint8List.fromList(base);
      // A 2000-byte semi-compressible replacement: one literal run that
      // compresses to several wire chunks at any cap.
      var rngState = 1234;
      int nextByte() {
        rngState = (rngState * 1103515245 + 12345) & 0x7FFFFFFF;
        return 0x41 + ((rngState >> 16) & 7);
      }

      image.setRange(1000, 3000, List<int>.generate(2000, (_) => nextByte()));
      fake.setRunningForTest(base);
      fake.statusCodecs = codecs;
      fake.advertiseNewOps = true; // STATUS bit, so caps are fetched
      fake.advertiseStream = false;
      // Wide preset: pacing stays in milliseconds instead of ~1 s/op,
      // which the raw profile's packet count would otherwise blow past.
      await fake.link.setRadioParams(const RadioParams(
        frequencyHz: 910525000,
        bandwidthHz: 500000,
        spreadingFactor: 7,
        codingRate: 5,
      ));
      final dir = await Directory.systemTemp.createTemp('compat_fallback_test');
      final app = AppState();
      app.resumeStore = ResumeStore(File('${dir.path}/ota_resume.bin'));
      final lib = FakeLibrary();
      app.library = lib;
      app.tcpLinkFactory = (_, __) => fake.link;
      await app.connectTcp(host: 'unused', port: 0);
      lib.addImage(base, env: env, version: 'v1.18.0-r3');
      final entry = lib.addImage(image, env: env, version: 'v1.18.0-r4');
      app.libraryEntries = await lib.list();
      app.selectTarget(fake.target);
      await app.probe();
      await app.selectLibraryEntryForUpdate(entry);
      return (app: app, dir: dir, image: image);
    }

    test('pre-stream firmware completes on the 120-byte LZ path', () async {
      final (app: app, dir: dir, image: image) =
          await compatApp(otaCodecDeflate);
      await app.runUpdate(version: 'v1.18.0-r4');
      expect(app.updatePhase, UpdatePhase.readyToApply);
      expect(fake.stagedImage, image);
      expect(fake.streamChunks, 0,
          reason: 'a node without OTA_FEAT_STREAM gets no stream blocks');
      expect(fake.literalZChunks, greaterThan(1));
      expect(fake.maxLiteralZData, lessThanOrEqualTo(otaLzMaxData),
          reason: 'without OTA_CODEC_LZ124 chunks stay at the old cap');
      await dir.delete(recursive: true);
    });

    test('small-window firmware completes with 124-byte LZ chunks', () async {
      final (app: app, dir: dir, image: image) =
          await compatApp(otaCodecDeflate4k | otaCodecLz124);
      await app.runUpdate(version: 'v1.18.0-r4');
      expect(app.updatePhase, UpdatePhase.readyToApply);
      expect(fake.stagedImage, image);
      expect(fake.streamChunks, 0);
      expect(fake.maxLiteralZData, otaLzMaxDataWide,
          reason: 'the LZ124 bit widens the chunk cap to the boundary');
      await dir.delete(recursive: true);
    });

    test('codec-less firmware completes on raw literals', () async {
      final (app: app, dir: dir, image: image) = await compatApp(0);
      await app.runUpdate(version: 'v1.18.0-r4');
      expect(app.updatePhase, UpdatePhase.readyToApply);
      expect(fake.stagedImage, image);
      expect(fake.literalZChunks, 0,
          reason: 'no codec advertised means no compressed chunks');
      expect(fake.streamChunks, 0);
      await dir.delete(recursive: true);
    });

    test('no local base falls back to Tier 0 (and its block-hash refusal)',
        () async {
      final (app: app, dir: dir, image: _) = await tier1App(withBase: false);
      await expectLater(
        app.runUpdate(version: 'v1.18.0-r4'),
        throwsA(isA<UpdateFlowException>()),
      );
      expect(app.log.any((l) => l.contains('local base not found')), isTrue);
      await dir.delete(recursive: true);
    });

    test('a running-image swap after sign-in falls back safely', () async {
      final (app: app, dir: dir, image: _) =
          await tier1App(withBase: true, swapRunningAfterProbe: true);
      await expectLater(
        app.runUpdate(version: 'v1.18.0-r4'),
        throwsA(isA<UpdateFlowException>()),
      );
      expect(app.log.any((l) => l.contains('no longer matches the repeater')),
          isTrue);
      await dir.delete(recursive: true);
    });

    test('Tier 1 does not need OP_BLOCK_HASH from the node', () async {
      final (app: app, dir: dir, image: image) = await tier1App(withBase: true);
      fake.blockHashSilent = true;
      await app.runUpdate(version: 'v1.18.0-r4');
      expect(app.updatePhase, UpdatePhase.readyToApply);
      expect(app.diffIsLocalPlan, isTrue);
      expect(fake.stagedImage, image);
      await dir.delete(recursive: true);
    });

    test('stop during Tier 1 planning cancels before anything stages',
        () async {
      final (app: app, dir: dir, image: _) = await tier1App(withBase: true);
      fake.infoGate = Completer<void>();
      final running = app.runUpdate(version: 'v1.18.0-r4');
      // Wait until the Tier 1 freshness OP_INFO is parked at the gate.
      for (var i = 0; i < 1000 && fake.gatedInfoRequests == 0; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      expect(fake.gatedInfoRequests, greaterThan(0),
          reason: 'Tier 1 freshness check should be in flight');
      app.stopComparison();
      fake.infoGate!.complete();
      await expectLater(
        running,
        throwsA(isA<UpdateComparisonCancelledException>()),
      );
      expect(app.updatePhase, UpdatePhase.idle);
      expect(fake.isStaging, isFalse,
          reason: 'a stopped comparison must never reach staging');
      await dir.delete(recursive: true);
    });
  });

  test('staged prefix verification uses firmware-sized hash ranges', () async {
    const env = 'Xiao_S3_WIO_repeater';
    // Larger than four 32 KB firmware hash ranges, so the verification must
    // use more than one exchange. The old single-range query was always
    // refused, so every legitimate resume failed.
    final image = _FakeCompanion._pattern(0x44, 200000);
    fake.setStagedBytes(image);
    fake.stagedHashQueries = 0;

    final app = AppState();
    final lib = FakeLibrary();
    app.library = lib;
    app.tcpLinkFactory = (_, __) => fake.link;
    await app.connectTcp(host: 'unused', port: 0);
    final entry = lib.addImage(image, env: env, version: 'v1.18.0-r5');
    app.libraryEntries = await lib.list();
    app.selectTarget(fake.target);
    await app.probe();
    await app.selectLibraryEntryForUpdate(entry);

    expect(await app.verifyStagedPrefix(fake.target, image.length), isNull);
    expect(fake.stagedHashQueries, greaterThan(1));
  });

  test('a lost ping is advisory — the update still proceeds', () async {
    const env = 'Xiao_S3_WIO_repeater';
    final base = _FakeCompanion._pattern(0x44, 512);
    final image = Uint8List.fromList(base);
    image[4] ^= 0xFF;
    fake.setRunningForTest(base);
    fake.advertiseNewOps = true;
    fake.pingSilent = true;

    final app = AppState();
    final lib = FakeLibrary();
    app.library = lib;
    app.tcpLinkFactory = (_, __) => fake.link;
    await app.connectTcp(host: 'unused', port: 0);
    final entry = lib.addImage(image, env: env, version: 'v1.18.0-r4');
    app.libraryEntries = await lib.list();
    app.selectTarget(fake.target);
    await app.probe();
    await app.selectLibraryEntryForUpdate(entry);
    // The fake node does not implement the block-hash oracle; supply the
    // same diff the real compare would produce, computed here.
    app.comparisonFactory =
        (img) async => remoteDiff(ops: computeDelta(base, img).ops);

    await app.runUpdate(version: entry.version);

    expect(app.updatePhase, UpdatePhase.readyToApply);
    expect(app.log.any((line) => line.contains('link check had no answer')),
        isTrue);
  });

  test('a compact radio2 refusal is translated for the operator', () async {
    const env = 'Xiao_S3_WIO_repeater';
    final base = _FakeCompanion._pattern(0x55, 512);
    final image = Uint8List.fromList(base);
    image[4] ^= 0xFF;
    fake.setRunningForTest(base);
    fake.advertiseNewOps = true;
    fake.radio2CommandReply = 'Err - state';

    final app = AppState();
    final lib = FakeLibrary();
    app.library = lib;
    app.tcpLinkFactory = (_, __) => fake.link;
    await app.connectTcp(host: 'unused', port: 0);
    final entry = lib.addImage(image, env: env, version: 'v1.18.0-r4');
    app.libraryEntries = await lib.list();
    app.selectTarget(fake.target);
    await app.probe();
    await app.selectLibraryEntryForUpdate(entry);
    app.radioPlan = RadioPlan(
      mode: RadioMode.radio2,
      preset: RadioPlan.suggestRadio2(app.livePreset!),
    );

    await expectLater(
      app.runUpdate(version: entry.version),
      throwsA(isA<UpdateFlowException>().having(
        (e) => e.deviceReply,
        'deviceReply',
        contains('radio2 conflicts'),
      )),
    );
    expect(app.updatePhase, UpdatePhase.failed);
  });

  test('a temporary-channel update arms the node and tunes the companion',
      () async {
    const env = 'Xiao_S3_WIO_repeater';
    final base = _FakeCompanion._pattern(0x66, 4096);
    final image = Uint8List.fromList(base);
    image[10] ^= 0xFF;
    fake.setRunningForTest(base);
    fake.advertiseNewOps = true;

    final app = AppState();
    app.tempRadioRenewal.now = () => DateTime(2026, 11, 19, 12);
    final lib = FakeLibrary();
    app.library = lib;
    app.tcpLinkFactory = (_, __) => fake.link;
    await app.connectTcp(host: 'unused', port: 0);
    final entry = lib.addImage(image, env: env, version: 'v1.18.0-r4');
    app.libraryEntries = await lib.list();
    app.selectTarget(fake.target);
    await app.probe();
    await app.selectLibraryEntryForUpdate(entry);
    // The fake node does not implement the block-hash oracle; supply the
    // same diff the real compare would produce. Assert the channel was
    // already armed when comparison starts — its queries must not use the
    // live mesh.
    app.comparisonFactory = (img) async {
      expect(fake.tempradioCommands, hasLength(1));
      expect(fake.tempradioCommands.first,
          endsWith(',${RadioPlan.tempRadioChunkMinutes}'));
      expect(app.updatePhase, UpdatePhase.comparing);
      return remoteDiff(ops: computeDelta(base, img).ops);
    };
    app.radioPlan = RadioPlan(
      mode: RadioMode.tempRadio,
      preset: RadioPlan.suggestTempRadio(app.livePreset!),
    );

    await app.runUpdate(version: entry.version);

    expect(app.updatePhase, UpdatePhase.readyToApply);
    // One arm plus the short restore; no renewal inside a short transfer.
    expect(fake.tempradioCommands, hasLength(2));
    expect(fake.tempradioCommands.first,
        endsWith(',${RadioPlan.tempRadioChunkMinutes}'));
    expect(fake.tempradioCommands.last, endsWith(',1'));
    expect(
        app.log.any((l) => l.contains('temporary channel renewed')), isFalse);
    expect(fake.link.calls.contains('setRadioParams'), isTrue);
  });

  test('a temporary-channel arm unreachable on live retries on temp', () async {
    // Regression: an interrupted earlier attempt left the node on its
    // temporary channel while the companion is back on live. The arm
    // command on live is never answered; the app must tune the companion
    // to the temporary preset and ask there instead of failing.
    const env = 'Xiao_S3_WIO_repeater';
    final base = _FakeCompanion._pattern(0x66, 4096);
    final image = Uint8List.fromList(base);
    image[10] ^= 0xFF;
    fake.setRunningForTest(base);
    fake.advertiseNewOps = true;
    fake.tempradioMisses = 1;

    final app = AppState();
    app.tempArmFirstTimeout = const Duration(milliseconds: 200);
    final lib = FakeLibrary();
    app.library = lib;
    app.tcpLinkFactory = (_, __) => fake.link;
    await app.connectTcp(host: 'unused', port: 0);
    final entry = lib.addImage(image, env: env, version: 'v1.18.0-r4');
    app.libraryEntries = await lib.list();
    app.selectTarget(fake.target);
    await app.probe();
    await app.selectLibraryEntryForUpdate(entry);
    app.comparisonFactory = (img) async {
      expect(fake.tempradioCommands, hasLength(1));
      return remoteDiff(ops: computeDelta(base, img).ops);
    };
    app.radioPlan = RadioPlan(
      mode: RadioMode.tempRadio,
      preset: RadioPlan.suggestTempRadio(app.livePreset!),
    );

    await app.runUpdate(version: entry.version);

    expect(app.updatePhase, UpdatePhase.readyToApply);
    expect(fake.tempradioDropped, 1);
    expect(
        app.log.any((l) => l.contains('trying the temporary channel')), isTrue);
    // The successful retry arm plus the short restore.
    expect(fake.tempradioCommands, hasLength(2));
    expect(fake.tempradioCommands.first,
        endsWith(',${RadioPlan.tempRadioChunkMinutes}'));
    expect(fake.tempradioCommands.last, endsWith(',1'));
  });

  test(
      'a temporary-channel arm tolerates the companion link dropping '
      'during the radio retune', () async {
    // Field pattern (Xiao S3 WIO BLE companion): arming the private
    // channel retunes the companion, the link drops, and every later
    // request failed with "BLE not connected" because nothing brought
    // the link back. The arm must wait for the companion's return and
    // verify/retry the tune instead of failing the update.
    const env = 'Xiao_S3_WIO_repeater';
    final base = _FakeCompanion._pattern(0x66, 4096);
    final image = Uint8List.fromList(base);
    image[10] ^= 0xFF;
    fake.setRunningForTest(base);
    fake.advertiseNewOps = true;
    final dropping = _DropOnceOnRadioLink();
    fake.link = dropping;
    dropping.frameHandler = fake._onCommandFrame;
    dropping.binaryRequestHandler = fake._onBinaryRequest;
    await dropping.connect();

    final app = AppState();
    app.tempRadioRenewal.now = () => DateTime(2026, 11, 19, 12);
    final lib = FakeLibrary();
    app.library = lib;
    app.tcpLinkFactory = (_, __) => dropping;
    await app.connectTcp(host: 'unused', port: 0);
    final entry = lib.addImage(image, env: env, version: 'v1.18.0-r4');
    app.libraryEntries = await lib.list();
    app.selectTarget(fake.target);
    await app.probe();
    await app.selectLibraryEntryForUpdate(entry);
    app.comparisonFactory =
        (img) async => remoteDiff(ops: computeDelta(base, img).ops);
    app.radioPlan = RadioPlan(
      mode: RadioMode.tempRadio,
      preset: RadioPlan.suggestTempRadio(app.livePreset!),
    );

    await app.runUpdate(version: entry.version);

    expect(app.updatePhase, UpdatePhase.readyToApply);
    expect(
        app.log.any((l) => l.contains('waiting for the companion to return')),
        isTrue,
        reason: '${app.log}');
    expect(app.log.any((l) => l.contains('companion tuned to')), isTrue);
    expect(dropping.passiveStarts, greaterThanOrEqualTo(1));
  });

  test(
      'a passive reconnect during the arm does not replace the live '
      'preset', () async {
    // Stock firmware saves the new preset before retuning; a passive
    // reconnect therefore sees the temporary preset. Capturing that as
    // companionPreset poisoned the restore and made the next off-mesh
    // update restore the companion to the private channel.
    const env = 'Xiao_S3_WIO_repeater';
    final base = _FakeCompanion._pattern(0x66, 4096);
    final image = Uint8List.fromList(base);
    image[10] ^= 0xFF;
    fake.setRunningForTest(base);
    fake.advertiseNewOps = true;
    final dropping = _SaveThenDropRadioLink();
    fake.link = dropping;
    dropping.frameHandler = fake._onCommandFrame;
    dropping.binaryRequestHandler = fake._onBinaryRequest;
    await dropping.connect();

    final app = AppState();
    app.tempRadioRenewal.now = () => DateTime(2026, 11, 19, 12);
    final lib = FakeLibrary();
    app.library = lib;
    app.tcpLinkFactory = (_, __) => dropping;
    await app.connectTcp(host: 'unused', port: 0);
    final entry = lib.addImage(image, env: env, version: 'v1.18.0-r4');
    app.libraryEntries = await lib.list();
    app.selectTarget(fake.target);
    await app.probe();
    final liveBefore = app.livePreset!;
    await app.selectLibraryEntryForUpdate(entry);
    app.comparisonFactory =
        (img) async => remoteDiff(ops: computeDelta(base, img).ops);
    app.radioPlan = RadioPlan(
      mode: RadioMode.tempRadio,
      preset: RadioPlan.suggestTempRadio(liveBefore),
    );

    await app.runUpdate(version: entry.version);

    expect(app.updatePhase, UpdatePhase.readyToApply);
    expect(app.log.any((l) => l.contains('companion already on')), isTrue,
        reason: '${app.log}');
    expect(app.companionPreset?.frequencyHz, liveBefore.frequencyHz,
        reason: 'passive reconnect must not store the private preset');
    expect(app.companionPreset?.bandwidthHz, liveBefore.bandwidthHz);
    expect(app.companionPreset?.spreadingFactor, liveBefore.spreadingFactor);
    expect(app.companionPreset?.codingRate, liveBefore.codingRate);
    expect(app.livePreset?.frequencyHz, liveBefore.frequencyHz);
  });

  test('a failed update publishes failed only after the radio restore ends',
      () async {
    // Regression: failed was published before runUpdate's finally restored
    // the radios, so the Transfer screen's retry/reconnect could start a
    // second runUpdate while the first was still unwinding cleanup.
    const env = 'Xiao_S3_WIO_repeater';
    final base = _FakeCompanion._pattern(0x66, 4096);
    final image = Uint8List.fromList(base);
    image[10] ^= 0xFF;
    fake.setRunningForTest(base);
    fake.advertiseNewOps = true;
    final gated = _GatedRestoreLink();
    fake.link = gated;
    gated.frameHandler = fake._onCommandFrame;
    gated.binaryRequestHandler = fake._onBinaryRequest;
    await gated.connect();

    final app = AppState();
    final lib = FakeLibrary();
    app.library = lib;
    app.tcpLinkFactory = (_, __) => gated;
    await app.connectTcp(host: 'unused', port: 0);
    final entry = lib.addImage(image, env: env, version: 'v1.18.0-r4');
    app.libraryEntries = await lib.list();
    app.selectTarget(fake.target);
    await app.probe();
    await app.selectLibraryEntryForUpdate(entry);
    app.comparisonFactory = (img) async => throw StateError('compare failed');
    app.radioPlan = RadioPlan(
      mode: RadioMode.tempRadio,
      preset: RadioPlan.suggestTempRadio(app.livePreset!),
    );

    final run = app.runUpdate(version: entry.version);
    await gated.restoreEntered.future.timeout(const Duration(seconds: 10));
    expect(app.updatePhase, isNot(UpdatePhase.failed),
        reason: 'failed must wait for the radio restore to finish');

    gated.restoreGate.complete();
    await expectLater(run, throwsA(isA<StateError>()));
    expect(app.updatePhase, UpdatePhase.failed);
    expect(app.log.join('\n'), contains('update failed'));
  });

  test('a temporary-channel update renews the window during the transfer',
      () async {
    const env = 'Xiao_S3_WIO_repeater';
    final base = _FakeCompanion._pattern(0x66, 4096);
    final image = Uint8List.fromList(base);
    image[10] ^= 0xFF;
    fake.setRunningForTest(base);
    fake.advertiseNewOps = true;

    final app = AppState();
    var now = DateTime(2026, 11, 19, 12);
    app.tempRadioRenewal.now = () => now;
    final lib = FakeLibrary();
    app.library = lib;
    app.tcpLinkFactory = (_, __) => fake.link;
    await app.connectTcp(host: 'unused', port: 0);
    final entry = lib.addImage(image, env: env, version: 'v1.18.0-r4');
    app.libraryEntries = await lib.list();
    app.selectTarget(fake.target);
    await app.probe();
    await app.selectLibraryEntryForUpdate(entry);
    // The fake node does not implement the block-hash oracle; supply the
    // same diff the real compare would produce. Arming has already happened
    // by the time this runs, so jump the clock past the renewal threshold
    // and the first transfer window boundary renews the channel.
    app.comparisonFactory = (img) async {
      now = now.add(const Duration(minutes: 11));
      return remoteDiff(ops: computeDelta(base, img).ops);
    };
    app.radioPlan = RadioPlan(
      mode: RadioMode.tempRadio,
      preset: RadioPlan.suggestTempRadio(app.livePreset!),
    );

    await app.runUpdate(version: entry.version);

    expect(app.updatePhase, UpdatePhase.readyToApply);
    // The arm, the mid-transfer renewal, and the short restore.
    expect(fake.tempradioCommands, hasLength(3));
    expect(fake.tempradioCommands[0],
        endsWith(',${RadioPlan.tempRadioChunkMinutes}'));
    expect(fake.tempradioCommands[1],
        endsWith(',${RadioPlan.tempRadioChunkMinutes}'));
    expect(fake.tempradioCommands.last, endsWith(',1'));
    expect(app.log.any((l) => l.contains('temporary channel renewed')), isTrue);
    // The renewal must be waited out: no transfer op may go out until the
    // node's ~2 s retune defer has passed, as the initial arm already
    // ensures. The bound stays well under the 3 s wait (a slow machine
    // only widens the gap) and far over the few ms the un-waited path
    // takes, so it cannot flake and cannot pass without the wait.
    final renewedAt = fake.tempradioCommandTimes[1];
    final nextOpAt =
        fake.binaryRequestTimes.firstWhere((t) => t.isAfter(renewedAt));
    expect(nextOpAt.difference(renewedAt),
        greaterThanOrEqualTo(const Duration(seconds: 2)));
  });

  test(
      'a temporary-channel update forces zero-hop on the companion and '
      'restores the saved route', () async {
    const env = 'Xiao_S3_WIO_repeater';
    final base = _FakeCompanion._pattern(0x66, 4096);
    final image = Uint8List.fromList(base);
    image[10] ^= 0xFF;
    fake.setRunningForTest(base);
    fake.advertiseNewOps = true;

    final app = AppState();
    app.tempRadioRenewal.now = () => DateTime(2026, 11, 19, 12);
    final lib = FakeLibrary();
    app.library = lib;
    app.tcpLinkFactory = (_, __) => fake.link;
    await app.connectTcp(host: 'unused', port: 0);
    final entry = lib.addImage(image, env: env, version: 'v1.18.0-r4');
    app.libraryEntries = await lib.list();
    // The repeater was reached through two relays on the live mesh, so
    // its stored companion path is two hops. Those relays are not
    // listening on the private preset.
    final savedPathLen = PathUtils.encodePathLen(1, 2);
    final savedPath = Uint8List.fromList([0xAA, 0xBB]);
    fake.target
      ..outPathLen = savedPathLen
      ..outPath = Uint8List.fromList(savedPath);
    app.selectTarget(fake.target);
    await app.probe();
    await app.selectLibraryEntryForUpdate(entry);
    // The comparison runs after arming: by then the companion must
    // already hold the zero-hop path, mirrored on the local contact.
    app.comparisonFactory = (img) async {
      expect(
          fake.link.contactPathWrites
              .any((w) => w.path.isEmpty && w.encodedPathLen == 0),
          isTrue,
          reason: 'zero-hop push happens before the comparison');
      expect(fake.target.outPathLen, 0);
      expect(fake.target.outPath, isEmpty);
      expect(app.log.any((l) => l.contains('zero-hop for the private channel')),
          isTrue);
      return remoteDiff(ops: computeDelta(base, img).ops);
    };
    app.radioPlan = RadioPlan(
      mode: RadioMode.tempRadio,
      preset: RadioPlan.suggestTempRadio(app.livePreset!),
    );

    await app.runUpdate(version: entry.version);

    expect(app.updatePhase, UpdatePhase.readyToApply);
    final writes = fake.link.contactPathWrites;
    // One zero-hop push when the plan arms, one again from the manual
    // transfer route, then the saved route back at restore.
    expect(writes.where((w) => w.path.isEmpty && w.encodedPathLen == 0),
        hasLength(2));
    expect(writes.last.path, savedPath);
    expect(writes.last.encodedPathLen, savedPathLen);
    expect(fake.target.outPathLen, savedPathLen);
    expect(fake.target.outPath, savedPath);
    expect(app.log.any((l) => l.contains('saved route to tower-1 restored')),
        isTrue);
    // The restore push must come after the companion radio restore (the
    // node restore command travels zero-hop before it, in the same
    // finally): restoring the path first would strand that command.
    final calls = fake.link.calls;
    expect(calls.lastIndexOf('setContactPath'),
        greaterThan(calls.lastIndexOf('setRadioParams')));
  });

  test('lost contact is classified by type, never by message', () {
    expect(isContactLostError(OtaContactLostException('any words')), isTrue);
    expect(isContactLostError(CompanionTimeoutException('any words')), isTrue);
    expect(isContactLostError(const DeviceCommandError.timeout()), isTrue);
    expect(isContactLostError(const DeviceCommandError.disconnected()), isTrue);
    // Definite node/protocol answers are not lost contact.
    expect(isContactLostError(const DeviceCommandError.device(1)), isFalse);
    expect(isContactLostError(const DeviceCommandError.disabled()), isFalse);
    expect(isContactLostError(const DeviceCommandError.malformed()), isFalse);
    expect(isContactLostError(CompanionDeviceError(1)), isFalse);
    expect(isContactLostError(OtaTransferException('lost contact')), isFalse);
    expect(isContactLostError(StateError('lost contact')), isFalse);
    expect(isContactLostError(UpdateFlowException('lost contact')), isFalse);
  });

  test('a fresh transfer that loses its link pauses and keeps staging',
      () async {
    final h = await _contactLossApp(fake);
    fake.dropLinkAfterAsks = 1;

    await expectLater(
      h.app.runUpdate(version: h.entry.version),
      throwsA(isA<UpdatePausedException>()),
    );

    // Paused, not failed: no abort was sent and the node still holds the
    // sixteen ops of the first window it acknowledged.
    expect(h.app.updatePhase, UpdatePhase.idle);
    expect(fake.abortCount, 0);
    expect(fake.isStaging, isTrue);
    expect(fake.stagedImage.length, 160);
    // The resume plan was persisted at the reported watermark (op 17 is
    // next), so reconnecting continues without re-sending those ops.
    expect(h.app.resumePlan, isNotNull);
    expect(h.app.resumePlan!.nextExpected, 17);
    expect(h.app.resumePlan!.frames.length, 22);
    final loaded = await h.app.resumeStore!.load();
    expect(loaded?.nextExpected, 17);
    expect(h.app.log.any((l) => l.contains('lost contact')), isTrue);
    await h.dir.delete(recursive: true);
  });

  test('a pause after re-sends saves the counters and a resume continues them',
      () async {
    final h = await _contactLossApp(fake);
    // Lose the first op so the first window is re-sent, then lose the link
    // after that window is acknowledged.
    fake.dropStreamOps = 1;
    fake.dropLinkAfterAsks = 3;

    await expectLater(
      h.app.runUpdate(version: h.entry.version),
      throwsA(isA<UpdatePausedException>()),
    );

    expect(h.app.resumePlan, isNotNull);
    expect(h.app.resumePlan!.nextExpected, 17);
    expect(h.app.resumePlan!.cumulativeRetries, greaterThan(0));
    expect(h.app.resumePlan!.cumulativeDuplicateOps, greaterThan(0));
    expect(h.app.resumePlan!.cumulativeFailedAsks, 0);
    final savedDuplicates = h.app.resumePlan!.cumulativeDuplicateOps;
    final loaded = await h.app.resumeStore!.load();
    expect(loaded?.cumulativeDuplicateOps, savedDuplicates);

    // Reconnect and resume to completion: the final summary keeps the
    // re-send count from the paused session.
    fake.link.rawTxError = null;
    await fake.link.connect();
    fake.dropLinkAfterAsks = null;
    h.app.resumeNextExpected = h.app.resumePlan!.nextExpected;
    await h.app.resumeTransfer();

    expect(h.app.updatePhase, UpdatePhase.readyToApply);
    expect(fake.stagedImage, h.image);
    expect(
        h.app.log.any((l) => l.contains('$savedDuplicates re-sends')), isTrue);
    await h.dir.delete(recursive: true);
  });

  test('a resumed transfer re-reads the node duty when the session lost it',
      () async {
    fake.dutycycleReply = '> 10.0%';
    final h = await _contactLossApp(fake);
    fake.dropLinkAfterAsks = 1;

    await expectLater(
      h.app.runUpdate(version: h.entry.version),
      throwsA(isA<UpdatePausedException>()),
    );

    // The probe read the duty cycle and the pause record kept it.
    expect(h.app.resumePlan!.nodeDutyCycle, 0.1);
    expect(h.app.log.join('\n'), contains('(node duty 10%)'));

    // A reconnect clears the in-memory fact, and the node's duty cycle
    // has changed since. The resume must pace by the node's current
    // duty, not fall back to the companion's alone.
    h.app.nodeDutyCycle = null;
    fake.dutycycleReply = '> 40.0%';
    fake.link.rawTxError = null;
    await fake.link.connect();
    fake.dropLinkAfterAsks = null;
    h.app.log.clear();
    h.app.resumeNextExpected = h.app.resumePlan!.nextExpected;

    await h.app.resumeTransfer();

    expect(h.app.updatePhase, UpdatePhase.readyToApply);
    expect(h.app.nodeDutyCycle, 0.4);
    expect(h.app.log.join('\n'), contains('(node duty 40%)'));
    await h.dir.delete(recursive: true);
  });

  test('pausing a temporary-channel transfer warns the node may stay there',
      () async {
    final h = await _contactLossApp(fake);
    h.app.radioPlan = RadioPlan(
      mode: RadioMode.tempRadio,
      preset: RadioPlan.suggestTempRadio(h.app.livePreset!),
    );
    h.app.companionReturnTimeout = const Duration(milliseconds: 100);
    fake.dropLinkAfterAsks = 1;

    await expectLater(
      h.app.runUpdate(version: h.entry.version),
      throwsA(isA<UpdatePausedException>()),
    );

    expect(h.app.resumePlan!.tempArmedAt, isNotNull);
    expect(
        h.app.log
            .any((l) => l.contains('may still be on the temporary channel')),
        isTrue);
    await h.dir.delete(recursive: true);
  });

  test('a companion timeout mid-transfer pauses instead of aborting', () async {
    final h = await _contactLossApp(fake);
    fake.dropLinkAfterAsks = 1;
    fake.dropLinkError = CompanionTimeoutException('binary request timed out');

    await expectLater(
      h.app.runUpdate(version: h.entry.version),
      throwsA(isA<UpdatePausedException>()),
    );

    expect(h.app.updatePhase, UpdatePhase.idle);
    expect(fake.abortCount, 0);
    expect(fake.isStaging, isTrue);
    expect(h.app.resumePlan?.nextExpected, 17);
    await h.dir.delete(recursive: true);
  });

  test('a link timeout mid-transfer pauses instead of aborting', () async {
    final h = await _contactLossApp(fake);
    fake.dropLinkAfterAsks = 1;
    fake.dropLinkError = const DeviceCommandError.timeout();

    await expectLater(
      h.app.runUpdate(version: h.entry.version),
      throwsA(isA<UpdatePausedException>()),
    );

    expect(h.app.updatePhase, UpdatePhase.idle);
    expect(fake.abortCount, 0);
    expect(fake.isStaging, isTrue);
    expect(h.app.resumePlan?.nextExpected, 17);
    await h.dir.delete(recursive: true);
  });

  test('a definite device error still fails a fresh transfer', () async {
    final h = await _contactLossApp(fake);
    fake.dropLinkAfterAsks = 1;
    fake.dropLinkError = const DeviceCommandError.device(3);

    await expectLater(
      h.app.runUpdate(version: h.entry.version),
      throwsA(isA<UpdateFlowException>()),
    );

    // Cleanup as before: the staged session is aborted on a fresh attempt.
    expect(h.app.updatePhase, UpdatePhase.failed);
    expect(fake.abortCount, 1);
    expect(fake.isStaging, isFalse);
    await h.dir.delete(recursive: true);
  });

  test('a resumed transfer that loses contact again pauses, then completes',
      () async {
    final h = await _contactLossApp(fake);
    fake.dropLinkAfterAsks = 1;
    await expectLater(
      h.app.runUpdate(version: h.entry.version),
      throwsA(isA<UpdatePausedException>()),
    );
    expect(h.app.resumePlan!.nextExpected, 17);

    // Reconnect and resume: the link drops again after three more ops,
    // before the resumed run can acknowledge them.
    fake.link.rawTxError = null;
    await fake.link.connect();
    fake.dropLinkAfterAsks = null;
    fake.binaryRequests = 0;
    fake.dropLinkAfterBinaryRequests = 3;
    h.app.resumeNextExpected = h.app.resumePlan!.nextExpected;
    await expectLater(
      h.app.resumeTransfer(),
      throwsA(isA<UpdatePausedException>()),
    );
    expect(h.app.updatePhase, UpdatePhase.idle);
    expect(fake.abortCount, 0);
    expect(fake.isStaging, isTrue);
    // The saved watermark did not regress on the resumed attempt.
    expect(h.app.resumePlan!.nextExpected, 17);

    // Reconnect once more and resume from the node's live watermark (it
    // committed three more ops): only the missing ops go out.
    fake.link.rawTxError = null;
    await fake.link.connect();
    fake.dropLinkAfterBinaryRequests = null;
    final liveFlow =
        UpdateFlow(client: CompanionClient(fake.link), link: fake.link);
    h.app.resumeNextExpected = await liveFlow.nextExpected(fake.target);
    expect(h.app.resumeNextExpected, 20);
    fake.binaryRequests = 0;

    await h.app.resumeTransfer();

    expect(h.app.updatePhase, UpdatePhase.readyToApply);
    expect(fake.abortCount, 0);
    expect(fake.stagedImage, h.image);
    // Remaining: two literal ops, OP_END and one ask. Nothing acknowledged
    // was re-sent and OP_START was not re-armed.
    expect(fake.binaryRequests, 4);
    await h.dir.delete(recursive: true);
  });

  test('a failed radio restore does not mask a contact-loss pause', () async {
    final h = await _contactLossApp(fake);
    h.app.radioPlan = RadioPlan(
      mode: RadioMode.tempRadio,
      preset: RadioPlan.suggestTempRadio(h.app.livePreset!),
    );
    fake.dropLinkAfterAsks = 1;
    // The comparison runs after the temporary channel is armed, so failing
    // companion radio writes from there on makes the restore (which tunes
    // the companion back) fail with a dead link, mid-pause.
    h.app.companionReturnTimeout = const Duration(milliseconds: 100);
    final compare = h.app.comparisonFactory;
    h.app.comparisonFactory = (img) async {
      fake.link.radioParamsError =
          const DeviceCommandError.disconnected(message: 'companion gone');
      return compare!(img);
    };

    await expectLater(
      h.app.runUpdate(version: h.entry.version),
      throwsA(isA<UpdatePausedException>()),
    );

    // The plan was persisted before the restore ran, and the restore
    // failure was logged instead of replacing the pause.
    expect(h.app.resumePlan?.nextExpected, 17);
    expect(fake.abortCount, 0);
    expect(h.app.log.any((l) => l.contains('companion radio restore failed')),
        isTrue);
    await h.dir.delete(recursive: true);
  });

  test('awaitVersion accepts any version answer after a rollback', () async {
    // Rollback has no expected version (it cannot know the previous stamp);
    // the old empty-stamp comparison never matched and reported failure
    // after the full two-minute timeout even when the node answered.
    final ok = await flow.awaitVersion(
      fake.target,
      'hunter2',
      '',
      timeout: const Duration(seconds: 2),
      interval: const Duration(milliseconds: 10),
    );
    expect(ok, isTrue);
  });

  test('awaitReady retries after a lost status reply', () async {
    fake.forceReady();
    final client = _ThrowFirstStatusClient(fake.link);
    final retryFlow = UpdateFlow(client: client, link: fake.link);
    final ready = await retryFlow.awaitReady(
      fake.target,
      timeout: const Duration(seconds: 1),
      interval: const Duration(milliseconds: 10),
    );
    expect(ready.state, OtaPhase.ready);
    expect(client.statusCalls, greaterThanOrEqualTo(2));
  });

  test('awaitReady reports a lost status reply only after the deadline',
      () async {
    final client = _ThrowFirstStatusClient(fake.link)..alwaysThrow = true;
    final retryFlow = UpdateFlow(client: client, link: fake.link);
    await expectLater(
      retryFlow.awaitReady(
        fake.target,
        timeout: const Duration(milliseconds: 30),
        interval: const Duration(milliseconds: 5),
      ),
      throwsA(isA<UpdateFlowException>()
          .having((e) => e.message, 'message', contains('did not answer'))),
    );
  });

  test('a second runUpdate is refused while one is in flight', () async {
    final h = await _contactLossApp(fake);
    final gate = Completer<RemoteDiffResult>();
    h.app.comparisonFactory = (_) => gate.future;

    final first = h.app.runUpdate(version: h.entry.version);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(h.app.updateRunning, isTrue);
    await expectLater(
      h.app.runUpdate(version: h.entry.version),
      throwsA(isA<StateError>()),
    );

    gate.completeError(StateError('stop'));
    await expectLater(first, throwsA(isA<StateError>()));
    expect(h.app.updateRunning, isFalse);
    await h.dir.delete(recursive: true);
  });

  test('a pause during staging is honored before the transfer starts',
      () async {
    final h = await _contactLossApp(fake,
        clientFactory: (link, app) => _CancelOnStageClient(link, app));

    await expectLater(
      h.app.runUpdate(version: h.entry.version),
      throwsA(isA<UpdatePausedException>()),
    );

    expect(h.app.updatePhase, UpdatePhase.idle);
    expect(h.app.resumePlan, isNotNull);
    expect(h.app.log.any((l) => l.contains('paused')), isTrue);
    await h.dir.delete(recursive: true);
  });

  test('a second apply is refused while one is already running', () async {
    final app = AppState();
    final first = expectLater(
        app.applyAndVerify(expectedVersion: 'v'), throwsA(isA<StateError>()));
    final second = expectLater(
        app.applyAndVerify(expectedVersion: 'v'), throwsA(isA<StateError>()));
    await Future.wait([first, second]);
    expect(app.applyRunning, isFalse);
  });

  test('rollback reports success once the node answers version', () async {
    final h = await _contactLossApp(fake);
    await h.app.rollback();
    expect(h.app.rolledBack, isTrue);
    expect(h.app.verifyMatched, isTrue);
    expect(h.app.updatePhase, UpdatePhase.done);
    await h.dir.delete(recursive: true);
  });

  test('a manual route override reaches the companion before comparison',
      () async {
    final h = await _contactLossApp(fake);
    h.app.manualRoutePath = 'c0ff';
    List<int>? pathAtCompare;
    final compare = h.app.comparisonFactory;
    h.app.comparisonFactory = (img) async {
      final writes = fake.link.contactPathWrites;
      if (writes.isNotEmpty) {
        pathAtCompare = Uint8List.fromList(writes.last.path);
      }
      return compare!(img);
    };

    await h.app.runUpdate(version: h.entry.version);

    expect(h.app.updatePhase, UpdatePhase.readyToApply);
    expect(pathAtCompare, [0xc0, 0xff],
        reason: 'the override must be applied before comparison queries');
    await h.dir.delete(recursive: true);
  });
}
