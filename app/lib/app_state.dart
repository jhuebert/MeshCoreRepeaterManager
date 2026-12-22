import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ble_ota_core/ble_ota_core.dart';
import 'package:companion_client/companion_client.dart';
import 'package:crypto/crypto.dart';
import 'package:dfu_core/dfu_core.dart';
import 'package:device_link/device_link.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:mesh_protocol/mesh_protocol.dart';
import 'package:ota_core/ota_core.dart';
import 'package:path_provider/path_provider.dart';
import 'package:wifi_ota_core/wifi_ota_core.dart';

import 'build_info.dart';
import 'services/ble_device_link.dart';
import 'services/ble_ota_connector.dart';
import 'services/dfu_connector.dart';
import 'services/dfu_images.dart';
import 'services/firmware_library.dart';
import 'services/github_source.dart';
import 'services/local_oracle.dart';
import 'services/ops_planner.dart';
import 'services/radio_plan.dart';
import 'services/resume_controller.dart';
import 'services/board_family.dart';
import 'services/wifi_connector.dart';
import 'services/wifi_ota_service.dart';
import 'services/wifi_status.dart';

export 'services/resume_controller.dart' show ResumeCheck;
export 'services/ops_planner.dart'
    show OpsWirePlan, planOpsWire, transferGateFeatures;
import 'services/resume_store.dart';
import 'services/temp_radio_renewal.dart';
import 'services/update_flow.dart';

enum ConnectionPhase { disconnected, connecting, connected }

/// Which release channel the firmware picker is showing. Both are sorted
/// newest-first; dev builds are their own tab rather than a switch buried
/// under the stable list.
enum ReleaseTrack { stable, dev }

/// A saved op stream resumed from the node's current watermark.
/// Signals that the operator paused a transfer. The node kept its staged
/// bytes and the app kept the plan, so this is not a failure.
class UpdatePausedException implements Exception {
  const UpdatePausedException();

  @override
  String toString() => 'Update paused';
}

/// The operator stopped the comparison before anything was staged.
class UpdateComparisonCancelledException implements Exception {
  const UpdateComparisonCancelledException();

  @override
  String toString() => 'Comparison stopped';
}

class ResumeRun {
  const ResumeRun(this.plan, this.nextExpected);

  final ResumePlan plan;
  final int nextExpected;
}

enum UpdatePhase {
  idle,
  probing,
  comparing,
  upToDate,
  staging,
  transferring,
  readyToApply,
  applying,
  verifying,
  done,
  failed,
}

/// How the selected image reaches the repeater.
enum OtaMethod { lora, ble, wifi, onlineFetch, dfu }

/// Which WiFi path the repeater offers. A repeater can only use one at a time,
/// so the app chooses from read-only facts before any command is sent.
enum WifiUploadMode { hotspot, lan }

/// How strongly an update was proved. Stock firmware cannot report an image
/// hash, so its WiFi update is only a version match.
enum VerificationLevel { hash, versionOnly }

/// True for the fork's retired `filter-v*` / `-filter-<sha>` naming. Used once
/// at startup to drop library entries that can no longer identify a release.
/// Match the actual retired shapes, not any string containing "filter": a
/// user-imported `my-filter-build.bin` is user data, not a stale release.
bool _hasRetiredNaming(String value) {
  final lower = value.toLowerCase();
  return RegExp(r'(^|[-_/])filter-v\d').hasMatch(lower) ||
      RegExp(r'-filter-[0-9a-f]{6,}').hasMatch(lower);
}

/// Delete only the library entries whose version or file name still uses the
/// retired `filter` naming, leaving imports and other saved versions alone.
/// Idempotent, so no schema marker is needed.
Future<List<LibraryEntry>> cleanRetiredLibraryEntries(
    FirmwareLibrary library) async {
  final stale = (await library.list())
      .where((e) =>
          e.origin == 'github' &&
          (_hasRetiredNaming(e.version) || _hasRetiredNaming(e.fileName)))
      .toList();
  for (final entry in stale) {
    await library.delete(entry);
  }
  return stale;
}

/// A saved update cannot continue when its image was just deleted, or when its
/// version label came from the retired naming scheme.
bool resumeNeedsClearing(ResumePlan plan, List<LibraryEntry> stale) =>
    _hasRetiredNaming(plan.version) ||
    stale.any((e) => e.sha256.toLowerCase() == plan.imageSha256.toLowerCase());

/// True when [error] means contact was lost, so a transfer should pause
/// (keeping the staged bytes on the node) rather than fail and abort them.
///
/// Classified by concrete type only, never by message text: the transfer
/// engine's typed [OtaContactLostException], a companion timeout, and the
/// link layer's timeout/disconnect errors. Definite device, disabled and
/// malformed replies are not lost contact: they fail as before.
bool isContactLostError(Object error) =>
    error is OtaContactLostException ||
    error is CompanionTimeoutException ||
    (error is DeviceCommandError &&
        (error.kind == DeviceCommandErrorKind.timeout ||
            error.kind == DeviceCommandErrorKind.disconnected));

/// Everything the UI binds to. The app has exactly one job — take a
/// repeater to a chosen firmware — so one state object with explicit steps
/// is the right shape. Navigation is a step flow (connect → target →
/// firmware → review → transfer → verify).
class AppState extends ChangeNotifier {
  AppState();

  /// Injectable for hermetic tests; defaults to the platform support dir.
  Future<Directory> Function()? applicationSupportDirectory;

  // ---------------- transport ----------------

  /// 'ble' or 'tcp': the bench-validation path is TCP to 127.0.0.1.
  String transportKind = 'ble';
  String tcpHost = '127.0.0.1';
  int tcpPort = defaultCompanionPort;

  ConnectionPhase connectionPhase = ConnectionPhase.disconnected;
  String? connectError;
  String companionName = '';

  /// The companion's path hash mode (0 = 1-byte, 1 = 2-byte, 2 = 3-byte), or
  /// null when it does not report one (protocol before v10).
  int? companionPathHashMode;
  String? _bleDeviceId;
  BluetoothDevice? _bleDevice;

  /// Test seam: overrides the TCP link built by [connectTcp] (the screen
  /// cannot inject one). Null in production, where a real TcpDeviceLink is
  /// built.
  RadioLink Function(String host, int port)? tcpLinkFactory;

  /// Test seam for the companion client; production builds a real one.
  CompanionClient Function(RadioLink link)? clientFactory;

  /// Test seam for the node-side comparison; production hashes the repeater.
  Future<RemoteDiffResult> Function(Uint8List image)? comparisonFactory;

  /// Test seam for the recovery probe; production builds a real controller.
  ResumeController Function(ResumePlan plan)? resumeControllerFactory;

  /// Test seam for joining the repeater's hotspot; widget tests never run OS
  /// network tooling.
  WifiConnector? wifiConnectorFactory;

  /// Test seam for the update page HTTP client.
  WifiOtaClient? wifiClientFactory;

  /// Test seam for the WiFi ops HTTP client.
  WifiOtaOpsClient? wifiOpsClientFactory;

  /// Test seam for the direct BLE OTA connector; widget tests never touch
  /// platform plugins.
  BleOtaConnector? bleOtaConnectorFactory;

  /// Test seam for the BLE DFU connector; widget tests never touch plugins.
  DfuConnector? dfuConnectorFactory;

  RadioLink? _link;
  CompanionClient? _client;
  UpdateFlow? _flow;

  /// Watches the adopted link so a transport-level auto-reconnect (the TCP
  /// link redials on its own after a drop) refreshes the companion facts
  /// adopted at connect time instead of leaving them stale for the session.
  StreamSubscription<LinkState>? _linkStateSub;

  /// In-flight [reconnect]; overlapping callers share one attempt instead of
  /// racing two link adoptions on the same companion.
  Future<void>? _reconnectFuture;

  /// True while the companion link is unexpectedly down. Screens use it
  /// to offer an in-place reconnect (which keeps the target, selection
  /// and radio plan) instead of sending the operator back to Connect,
  /// where reconnecting through Disconnect would discard all of it.
  bool linkDown = false;

  RadioLink? get link => _link;
  CompanionClient? get client => _client;
  UpdateFlow? get flow => _flow;

  // ---------------- target ----------------

  List<Contact> contacts = const [];
  Contact? target;

  /// True while the companion's contact list is being fetched. The list can
  /// take a while over BLE, so the Connect and Repeater steps show progress
  /// instead of an empty screen.
  bool contactsLoading = false;

  /// Set when the last contact fetch failed; the Repeater step offers a
  /// reload instead of claiming the companion knows no repeaters.
  String? contactsError;

  /// The total the companion reported in `RESP_CODE_CONTACTS_START`. When it
  /// exceeds [contacts] after a retry, the Repeater step says how many
  /// contacts are missing instead of silently showing a partial list.
  int? contactsReportedTotal;

  /// How many contacts the companion reported but did not deliver.
  int get contactsMissingCount {
    final total = contactsReportedTotal;
    if (total == null) return 0;
    final missing = total - contacts.length;
    return missing > 0 ? missing : 0;
  }

  int _contactsLoadGeneration = 0;
  Future<void>? _contactsRefreshInFlight;

  /// Admin password for the current session only — never persisted. May be
  /// empty when the companion's key already holds admin rights on the node
  /// (the repeater's ACL grants admin without a password).
  String adminPassword = '';

  OtaStatus? nodeStatus;

  /// What the node said in the `OP_INFO` handshake: capabilities, target id,
  /// and the running image's full SHA-256. That hash invalidates a saved
  /// resume when the node changes; it is not needed to build a diff. Null on
  /// firmware without the handshake.
  OtaNodeInfo? nodeInfo;

  /// The node's primary radio preset, read with `get radio` while checking
  /// it. Used to suggest and validate the off-mesh transfer settings.
  LoRaPreset? nodePreset;

  /// The node's duty-cycle limit as a fraction (0..1), read with
  /// `get dutycycle` while checking it. Null when the node did not
  /// answer, so pacing falls back to the companion duty alone.
  double? nodeDutyCycle;

  /// Whether radio2 is enabled on the node, and its status line, read with
  /// `radio2 status`. `null` means the question was not answered.
  bool? radio2Enabled;
  String? radio2Status;

  bool probing = false;

  /// True while [findNewRoute] clears the saved route and signs in by flood.
  bool findingRoute = false;
  String? probeError;

  /// True when the last sign-in probe went unanswered (a timeout), as
  /// opposed to refused (wrong password) or answered without the OTA CLI.
  /// Only then may the sign-in step offer [findNewRoute]: a dead route is
  /// the one failure a flood sign-in can fix, and clearing a working
  /// route over a wrong password would only lose it.
  bool probeTimedOut = false;

  bool get otaSupported => nodeStatus != null;

  // ---------------- update method ----------------

  /// The operator's choice on the Radio step. LoRa is the default so an
  /// existing wizard run is unchanged.
  OtaMethod otaMethod = OtaMethod.lora;

  /// True after Sign in falls back from a non-OTA (stock) repeater.
  bool wifiOnlyMode = false;

  /// `board` reply and its matched ESP32 environment, read on stock firmware.
  String? boardReply;
  String? stockBoardEnvironment;

  /// The stock board's matched nRF52 environment, when the board probe
  /// matched one. DFU onboarding for stock nRF52 keys off this fact.
  String? stockNrf52Environment;

  /// The board reply's matched nRF52 environment on any firmware. Read
  /// with `board` in the probe (read-only); DFU eligibility keys off it.
  String? nrf52Environment;

  /// Observer WiFi facts, read only. The SSID is a network name, never a key.
  WifiLinkState wifiLink = WifiLinkState.unknown;
  String? wifiSsid;

  /// Which of the two mutually exclusive WiFi paths applies. Derived, never
  /// stored, so a changed probe result cannot leave a stale choice behind.
  WifiUploadMode get wifiMode =>
      wifiLanAvailable ? WifiUploadMode.lan : WifiUploadMode.hotspot;

  /// State for the WiFi upload and the observer's direct download.
  Uri? wifiOtaUrl;
  double wifiProgress = 0;
  String? wifiProblem;
  bool wifiPreflight = false;
  WifiNetStatus? onlineNetStatus;
  VerificationLevel verificationLevel = VerificationLevel.hash;

  /// The observer reports online fetch with a feature bit; a stock repeater
  /// never does.
  bool get onlineFetchSupported => nodeInfo?.supportsOnlineFetch ?? false;

  /// A fork ESP32 has the dual-slot OTA engine. A stock repeater qualifies
  /// only when its `board` reply matches a known app-slot environment.
  bool get wifiUploadSupported {
    if (wifiOnlyMode) return stockBoardEnvironment != null;
    final info = nodeInfo;
    if (info == null || info.slotSize <= 0) return false;
    final board = detectedBoard;
    // An older fork build may predate the target-id handshake; keep the page
    // path available when the board cannot be named.
    if (board == null) return true;
    return !isNonEsp32Environment(board);
  }

  /// True when the fork serves LoRa OTA ops over WiFi. The app prefers this
  /// path and falls back to the stock update page otherwise.
  bool get wifiOpsSupported =>
      !wifiOnlyMode &&
      (nodeInfo?.supportsWifiOta ?? false) &&
      (nodeInfo?.slotSize ?? 0) > 0;

  /// State for the direct BLE OTA ops transfer.
  double bleOtaProgress = 0;
  String? bleOtaProblem;

  /// Host-platform check matching the companion BLE support. Overridable in
  /// tests. Windows has no flutter_blue_plus implementation.
  bool bleOtaPlatformSupported =
      PlatformBleOtaConnector.bleOtaPlatformSupported;

  /// True when the repeater advertises the BLE OTA ops feature and has an
  /// OTA slot to stage into.
  bool get bleOtaSupported =>
      !wifiOnlyMode &&
      bleOtaPlatformSupported &&
      (nodeInfo?.supportsBleOta ?? false) &&
      (nodeInfo?.slotSize ?? 0) > 0;

  /// True for an nRF52 repeater whose `ota status` or stock board reply
  /// makes BLE DFU eligible. A seeded node (OTA slot present) keeps DFU
  /// offered but never forced; the seed install itself stays USB only.
  bool get dfuSupported {
    if (wifiOnlyMode) return stockNrf52Environment != null;
    if (nrf52Environment != null) return true;
    final matched = boardReply != null
        ? nrf52EnvironmentForBoard(boardReply!, knownEnvironments)
        : null;
    if (matched != null) return true;
    return detectedBoard != null && isNrf52Environment(detectedBoard!);
  }

  /// True when the checked node carries an OTA slot (a seeded build). DFU on
  /// such a node must install the matching `*_repeater_ota` image.
  bool get dfuSeeded => !wifiOnlyMode && (nodeInfo?.slotSize ?? 0) > 0;

  /// Rollback is available after DFU only when the node kept its verified
  /// spare slot. A plain DFU has no rollback: the old image is replaced.
  bool get dfuRollbackAvailable => dfuSeeded;

  /// State for the BLE DFU transfer.
  double dfuProgress = 0;
  String? dfuProblem;
  bool dfuPreflight = false;

  /// True when the transfer stopped at the DFU mode prompt: the CLI trigger
  /// did not answer, so the operator holds BOOT, taps reset, and taps Retry.
  bool dfuNeedsButton = false;

  /// The manual fallback for platforms with no DFU path.
  static const String dfuManualFallback =
      'Bluetooth DFU is not available on this platform. Use the '
      'Nordic DFU app on Android to transfer the image, then retry.';

  /// Planned op stream for the current direct BLE/WiFi attempt. Kept in RAM
  /// so a retry after a dropped link resumes the exact frames the node was
  /// armed with instead of comparing again for a possibly different stream.
  _OpsPlanCacheEntry? _opsPlanCache;

  /// Total wire bytes of the current BLE/WiFi op stream. Progress is byte
  /// weighted on the same basis, so the transfer screen shows this total
  /// rather than the image or uncompressed delta literal size.
  int? opsTransferTotalBytes;

  /// Drop BLE transfer state so the next attempt starts clean.
  void clearBleRun() {
    bleOtaProgress = 0;
    bleOtaProblem = null;
    opsTransferTotalBytes = null;
  }

  /// True after a WiFi ops transfer reached ready. Commit then goes over
  /// WiFi too; ElegantOTA reboots on upload and has no commit step.
  bool _wifiOpsActive = false;

  bool get wifiOpsActive => _wifiOpsActive;

  /// The connector that joined the local-only hotspot, so the Android
  /// process binding can be released as soon as the update no longer needs
  /// the AP. Without this, GitHub/asset lookups fail until the app restarts.
  WifiConnector? _hotspotConnector;
  bool _hotspotJoined = false;

  Future<void> _leaveHotspot() async {
    if (!_hotspotJoined) return;
    _hotspotJoined = false;
    final connector = _hotspotConnector;
    _hotspotConnector = null;
    try {
      await connector?.leave();
    } catch (_) {}
  }

  /// Stored credentials or a live station mean `start ota` serves on the LAN.
  /// Otherwise it opens the `MeshCore-OTA` hotspot.
  bool get wifiLanAvailable =>
      !wifiOnlyMode &&
      onlineFetchSupported &&
      (wifiLink == WifiLinkState.connected || wifiSsid != null);

  void setOtaMethod(OtaMethod method) {
    // Recovered facts describe an image this repeater staged itself; they
    // are only a selection while the download method is the one that
    // applies it. Cleared even when the method is unchanged, because a
    // restore may have set them while another method was already active.
    if (method != OtaMethod.onlineFetch) _clearRecoveredSelection();
    if (otaMethod == method) return;
    otaMethod = method;
    clearWifiRun();
    clearBleRun();
    clearDfuRun();
    notifyListeners();
  }

  /// Drop DFU state so the next attempt starts from preflight.
  void clearDfuRun() {
    dfuProgress = 0;
    dfuProblem = null;
    dfuPreflight = false;
    dfuNeedsButton = false;
  }

  /// Drop the page address so the next attempt re-arms it. A failed preflight
  /// keeps it, so Transfer's Retry does not start a second web server.
  void clearWifiRun() {
    unawaited(_leaveHotspot());
    wifiOtaUrl = null;
    _wifiOpsActive = false;
    wifiProgress = 0;
    wifiProblem = null;
    wifiPreflight = false;
    onlineNetStatus = null;
    opsTransferTotalBytes = null;
  }

  // ---------------- firmware selection ----------------

  GitHubSource? _source;

  /// Test seam for a hermetic GitHub source. Production uses [_openSource].
  GitHubSource Function()? sourceFactory;
  Catalog? catalog;
  bool catalogLoading = false;
  ReleaseTrack releaseTrack = ReleaseTrack.stable;
  String? catalogError;

  /// When on, the app never reaches GitHub: the picker shows only versions
  /// already saved on this device. Persisted, because the field is exactly
  /// where the setting matters (no signal, app restarted).
  bool offlineMode = false;

  /// Opt-in: a region (e.g. `sco`) the app scopes its own floods to, for
  /// meshes whose repeaters refuse unscoped floods (`region denyf *`).
  /// Empty leaves the companion's scope alone.
  String floodScope = '';

  /// Whether the companion marks [c] as a favourite. Read-only: MCRM reports
  /// the companion's bit and never manages it.
  bool isFavourite(Contact c) => c.isFavourite;

  /// [list] with companion-favourited contacts first, each group in its
  /// original order.
  List<Contact> favouritesFirst(List<Contact> list) =>
      [...list.where(isFavourite), ...list.where((c) => !isFavourite(c))];
  File? _settingsFile;

  /// The release currently being saved for offline use (a second save waits).
  String? downloadingReleaseTag;

  /// The board (build environment) the firmware picker is scoped to. It is
  /// pre-filled from the node's `OP_INFO` target id as soon as the catalog or
  /// library knows that environment's name.

  FirmwareLibrary? library;
  List<LibraryEntry> libraryEntries = const [];

  /// A GitHub asset chosen for install.
  FirmwareAsset? selectedAsset;

  /// A library entry chosen for install (offline mode, or a custom `.bin`).
  LibraryEntry? selectedLibraryEntry;

  /// Board the operator assigned to an image whose file name has none. The
  /// node needs its build id in the OTA start op; this is how we get one when
  /// the handshake did not answer. Never persisted — it belongs to this
  /// selection only.
  String? selectedBoardOverride;

  /// True when an image is selected but neither the file name nor the node
  /// gave us a board, so the operator still has to choose one.
  bool needsBoardForImage = false;

  Uint8List? _selectedImage;
  Uint8List? get selectedImage => _selectedImage;

  /// Selection facts restored from a saved observer-download plan, for the
  /// case where no local image bytes are on this device. The repeater
  /// already holds the verified image, so the apply only needs its SHA-256,
  /// size and version to prove the result after the reboot. Cleared whenever
  /// an explicit selection is made.
  String? _recoveredSha256;
  int? _recoveredImageSize;
  String? _recoveredVersion;
  int? _recoveredTargetId;
  bool imageLoading = false;
  String? imageError;

  /// The diff computed by hashing the node's running image. No local copy of
  /// the old firmware is needed: the node is the oracle for its bytes.
  RemoteDiffResult? remoteDiff;

  LocalOracle? _localOracle;

  /// Tier 1 (bonus) local-base oracle. Created on first use so tests that
  /// never compare never touch the library/catalog machinery.
  LocalOracle _oracle() => _localOracle ??= LocalOracle(
        openLibrary: _openLibrary,
        catalogProvider: () async {
          if (catalog == null && !offlineMode) await loadCatalog();
          return catalog;
        },
        offline: () => offlineMode,
        downloadAsset: (asset) async =>
            (await _openSource()).downloadAsset(asset),
      );
  RemoteDiffProgress? compareProgress;
  bool comparing = false;
  String? compareError;

  /// Set by the Transfer screen's Stop button while a comparison is running.
  /// Deliberately separate from `cancelRequested`, which belongs to the
  /// transfer and is reset when it starts.
  bool _compareCancelled = false;

  /// Stop an in-flight comparison without staging anything.
  void stopComparison() => _compareCancelled = true;

  /// The connected node must implement OP_BLOCK_HASH for a remote diff. The
  /// app does not carry a legacy local-delta path.
  bool get blockHashSupported =>
      nodeInfo != null && (nodeInfo!.features & otaFeatBlockHash) != 0;

  /// True when [remoteDiff] came from the Tier 1 local planner. Its ops
  /// have many small literal runs, so trial compression starts lower.
  bool diffIsLocalPlan = false;

  /// The verified local base the current local plan was computed against,
  /// kept so the stream planner can price PATCH tokens. Null for a remote
  /// (Tier 0) plan, which never emits PATCH.
  Uint8List? diffBaseImage;

  /// Drop a comparison that belongs to another node or another image.
  void clearComparison() {
    remoteDiff = null;
    compareProgress = null;
    compareError = null;
    comparing = false;
    diffIsLocalPlan = false;
    diffBaseImage = null;
    opsTransferTotalBytes = null;
  }

  // ---------------- radio ----------------

  /// How the transfer reaches the node: the live mesh, a temporary private
  /// preset shared by both ends, or the repeater's second preset.
  RadioPlan radioPlan = const RadioPlan();

  /// The companion's live preset (read when a connection is adopted).
  LoRaPreset? companionPreset;

  /// The preset the companion was on before an off-mesh plan moved it, so it
  /// can be put back afterwards.
  LoRaPreset? _restorePreset;

  /// Whether this update enabled radio2 on the node (and must turn it off
  /// again). False when the node already had radio2 enabled.
  bool _enabledRadio2ForUpdate = false;

  /// The companion contact path saved before an off-mesh plan forced it
  /// zero-hop, and its encoded length. Null when no plan saved one.
  int? _savedContactPathLen;
  Uint8List? _savedContactPath;

  /// The repeater's configured radio2 preset, when it reported one. Used as
  /// the source of truth instead of asking the operator to guess it.
  LoRaPreset? radio2Preset;

  /// Whether the suggested preset may still follow the node/image; an
  /// operator edit pins it.
  bool _radioPresetAuto = true;

  /// Whether the radio has been moved off the live preset for this transfer.
  bool _radioMoved = false;

  /// Timing and failure count for the automatic `tempradio` renewal. Two
  /// consecutive failures pause the transfer so a resume can arm a fresh
  /// window rather than continue on a reverted channel.
  final TempRadioRenewal tempRadioRenewal = TempRadioRenewal();

  String? radioPlanError;

  // ---------------- update ----------------

  UpdatePhase updatePhase = UpdatePhase.idle;
  TransferProgress? progress;
  final List<String> log = [];
  bool cancelRequested = false;

  /// True while a transfer/compare/apply is driving the link. Screens use
  /// this to block navigation that could start a second concurrent run.
  bool _updateRunning = false;
  bool get updateRunning => _updateRunning;

  bool _applyRunning = false;
  bool get applyRunning => _applyRunning;

  /// How often an observer download polls the repeater. Tests shorten it.
  @visibleForTesting
  Duration onlineFetchPollInterval = const Duration(seconds: 5);

  /// Whether the node answered with the newly sent image's hash (the only
  /// proof an update worked — see AGENTS.md).
  bool verifyMatched = false;

  /// Why the last apply attempt ended, so the verify screen can offer a retry
  /// when the node is still holding a verified staged image.
  ApplyOutcome? applyOutcome;

  /// Whether the last completed action was a rollback. The verify screen must
  /// never present a rollback as a verified update.
  bool rolledBack = false;

  // ---------------- interrupted update ----------------

  /// A saved op stream from an update that did not finish. Null once the
  /// update is applied, discarded, or the file fails to parse.
  ResumePlan? resumePlan;
  ResumeStore? resumeStore;

  /// Literal bytes in the saved op stream, the resumed transfer's progress
  /// total. Counted exactly like the transfer engine counts the prefix it
  /// already sent, so "sent / total" stays coherent after a resume instead
  /// of falling back to the full image size. Null with no saved stream.
  int? get resumeLiteralBytes {
    final plan = resumePlan;
    if (plan == null || plan.frames.isEmpty) return null;
    final total = WireOps(plan.frames).uniqueLiteralBytes;
    return total > 0 ? total : null;
  }

  /// What the last reconnect check found; drives the recovery screen's one
  /// main action. Never claims success: that still needs the node's hash.
  ResumeCheck resumeCheck = ResumeCheck.idle;
  String? resumeProblem;
  int? resumeNextExpected;
  OtaStatus? resumeStatus;
  bool resumeBusy = false;

  // ---------------- lifecycle ----------------

  Future<Directory> _supportDirectory() async {
    final override = applicationSupportDirectory;
    return override == null ? getApplicationSupportDirectory() : override();
  }

  Future<FirmwareLibrary> _openLibrary() async {
    final existing = library;
    if (existing != null) return existing;
    final support = await _supportDirectory();
    final opened = await FirmwareLibrary.open(support);
    library = opened;
    return opened;
  }

  Future<GitHubSource> _openSource() async {
    final existing = _source;
    if (existing != null) return existing;
    final factory = sourceFactory;
    if (factory != null) return _source = factory();
    final dir = await getTemporaryDirectory();
    _source = GitHubSource(
      fetchJson: httpFetchJson,
      fetchBytes: httpFetchBytes,
      cacheFile: File('${dir.path}/meshcore_repeater_manager_catalog.json'),
    );
    return _source!;
  }

  Future<void> initServices() async {
    try {
      final support = await _supportDirectory();
      _settingsFile = File('${support.path}/ota_settings.json');
      resumeStore = ResumeStore(File('${support.path}/ota_resume.bin'));
      resumePlan = await resumeStore?.load();
      if (await _settingsFile!.exists()) {
        final decoded = jsonDecode(await _settingsFile!.readAsString());
        if (decoded is Map && decoded['offline'] == true) offlineMode = true;
        final scope = decoded is Map ? decoded['floodScope'] : null;
        if (scope is String && validFloodScope(scope)) floodScope = scope;
        // Older builds persisted a local `favourites` list. Favourites now
        // come from the companion's contact flags; the legacy key is ignored
        // and drops out when a setting is next written.
      }
    } catch (_) {
      // Settings are a convenience; a read failure must not stop the app.
    }
    final lib = await _openLibrary();
    // The fork renamed its releases and dropped the build stamp from asset
    // names. Saved entries carrying the old names can no longer match a
    // release, so remove just those, leaving imports and the offline setting
    // alone.
    final stale = await cleanRetiredLibraryEntries(lib);
    if (stale.isNotEmpty) {
      final plan = resumePlan;
      if (plan != null && resumeNeedsClearing(plan, stale)) {
        await resumeStore?.clear();
        resumePlan = null;
      }
    }
    libraryEntries = await lib.list();
    notifyListeners();
  }

  Future<void> setOfflineMode(bool value) async {
    if (offlineMode == value) return;
    offlineMode = value;
    notifyListeners();
    await _writeSettings();
    if (!offlineMode && catalog == null) unawaited(loadCatalog());
  }

  /// A region name: letters, digits and dashes, with an optional leading `#`.
  static bool validFloodScope(String value) =>
      RegExp(r'^#?[A-Za-z0-9-]{1,30}$').hasMatch(value.trim());

  /// Set the flood scope region. Empty turns scoping off. Returns false (and
  /// keeps the old value) when [value] is not a region name.
  Future<bool> setFloodScope(String value) async {
    final v = value.trim().replaceFirst(RegExp(r'^#'), '').toLowerCase();
    if (v.isNotEmpty && !validFloodScope(v)) return false;
    if (v == floodScope) return true;
    floodScope = v;
    notifyListeners();
    await _writeSettings();
    return true;
  }

  /// Run [action] with the companion's floods scoped to [floodScope], then
  /// reset the companion to its default scope. Does nothing extra when no
  /// region is set or [floods] is false (the request goes direct).
  Future<T> _withFloodScope<T>(bool floods, Future<T> Function() action) async {
    final link = _link;
    if (!floods || floodScope.isEmpty || link == null) return action();
    try {
      await link.setFloodScope(floodScopeKeyFor(floodScope));
      log_('floods scoped to #$floodScope');
    } catch (e) {
      log_('could not scope floods to #$floodScope: $e');
      return action();
    }
    try {
      return await action();
    } finally {
      try {
        await link.setFloodScope(null);
      } catch (_) {
        // The companion keeps the scope until it reconnects; harmless.
      }
    }
  }

  /// Every persisted setting, written together so one switch never drops
  /// another.
  Map<String, Object?> _settingsJson() => {
        'offline': offlineMode,
        'floodScope': floodScope,
      };

  Future<void> _writeSettings() async {
    try {
      final file = _settingsFile;
      if (file != null) {
        await file.writeAsString(jsonEncode(_settingsJson()), flush: true);
      }
    } catch (_) {
      // Best effort: the setting still works for this session.
    }
  }

  // ---------------- connection ----------------

  Future<void> connectBle(BluetoothDevice device) async {
    await _disposeLink();
    connectionPhase = ConnectionPhase.connecting;
    connectError = null;
    transportKind = 'ble';
    _bleDevice = device;
    _bleDeviceId = device.remoteId.str;
    notifyListeners();
    try {
      final ble = BleDeviceLink(device: device);
      await ble.connect();
      await _adoptLink(ble);
    } catch (e) {
      connectionPhase = ConnectionPhase.disconnected;
      connectError = 'BLE connect failed: $e';
      notifyListeners();
    }
  }

  Future<void> connectTcp({
    required String host,
    required int port,
  }) async {
    await _disposeLink();
    connectionPhase = ConnectionPhase.connecting;
    connectError = null;
    transportKind = 'tcp';
    tcpHost = host;
    tcpPort = port;
    notifyListeners();
    try {
      final tcp = tcpLinkFactory?.call(host, port) ??
          TcpDeviceLink(host: host, port: port);
      await tcp.connect();
      await _adoptLink(tcp);
    } catch (e) {
      connectionPhase = ConnectionPhase.disconnected;
      connectError = 'TCP connect failed: $e';
      notifyListeners();
    }
  }

  Future<void> _adoptLink(RadioLink link) async {
    final previous = _link;
    _link = link;
    await _linkStateSub?.cancel();
    linkDown = false;
    _linkStateSub = link.state.listen((state) => _onLinkState(link, state));
    final factory = clientFactory;
    _client = factory != null
        ? factory(link)
        : CompanionClient(link, onUnexpectedMessage: (m) {
            log_('unrelated msg from ${bytesToHex(m.senderPrefix)}: ${m.text}');
          });
    _flow = UpdateFlow(client: _client!, link: link, onLog: log_);
    // [reconnect] adopts over the old link without [_disposeLink] (target
    // and method must survive a network switch), but the superseded link
    // must still be disconnected: a TCP link left adopted-out would keep
    // redialing forever and kick the live connection off the companion,
    // which serves a single TCP client at a time.
    if (previous != null && !identical(previous, link)) {
      try {
        await previous.disconnect();
      } catch (_) {}
    }
    try {
      _applySelfInfo(await link.selfInfo());
    } catch (_) {
      companionName = '';
    }
    // A previous session may have died with its flood scope still set on
    // the companion: the override lives in RAM and survives reconnects,
    // so clear it before this session floods anything.
    try {
      await link.setFloodScope(null);
    } catch (_) {
      // Older companions do not know the command; nothing to reset.
    }
    try {
      final device = await link.deviceInfo();
      companionPathHashMode =
          device.firmwareVerCode >= 10 ? device.pathHashMode : null;
    } catch (_) {
      companionPathHashMode = null;
    }
    await _drainQueuedMessages();
    await _refreshContacts();
    connectionPhase = ConnectionPhase.connected;
    notifyListeners();
  }

  void _applySelfInfo(ParsedSelfInfo info) {
    companionName = info.nodeName;
    companionPreset = LoRaPreset(
      frequencyHz: info.radioParams.frequencyHz,
      bandwidthHz: info.radioParams.bandwidthHz,
      spreadingFactor: info.radioParams.spreadingFactor,
      codingRate: info.radioParams.codingRate,
    );
  }

  /// Drain messages queued on the companion while no client was syncing.
  /// A virtual companion on a busy mesh can hold dozens of stale messages;
  /// left in place they bury the first CLI replies behind them and late
  /// replies can be consumed by later exchanges. Best effort and time
  /// bounded: a companion that does not answer syncs must not block the
  /// connection, and an exchange must never be robbed of its reply.
  Future<void> _drainQueuedMessages() async {
    final client = _client;
    if (client == null || client.busy) return;
    try {
      final drained = await client.drainMessages(
        perMessageTimeout: const Duration(milliseconds: 500),
        timeout: const Duration(seconds: 5),
      );
      if (drained > 0) {
        log_('discarded $drained queued companion message(s)');
      }
    } catch (_) {}
  }

  /// A transport-level drop silently redialed the companion. Refresh the
  /// facts captured at adopt time (its preset or contacts may have changed
  /// while it was away, e.g. a companion reboot). Contacts are skipped
  /// mid-transfer so the refresh cannot interleave with op exchanges.
  void _onLinkState(RadioLink link, LinkState state) {
    if (!identical(_link, link)) return;
    if (state == LinkState.disconnected) {
      if (!linkDown) {
        linkDown = true;
        log_('companion link lost');
        // TCP redials by itself; BLE does not. Arm the OS-level passive
        // reconnect so a companion that dropped or rebooted (a radio
        // retune can do that) restores the same link object when it
        // comes back, instead of leaving every later request to fail
        // with "BLE not connected". An operator disconnect never reaches
        // here: _disposeLink cancels this subscription first.
        if (link is PassiveConnectLink) {
          unawaited(_armPassiveReconnect(link as PassiveConnectLink));
        }
      }
      return;
    }
    if (state != LinkState.connected || !linkDown) return;
    linkDown = false;
    notifyListeners();
    unawaited(_refreshAfterReconnect(link));
  }

  Future<void> _armPassiveReconnect(PassiveConnectLink link) async {
    try {
      await link.startPassiveConnect();
    } catch (e) {
      log_('could not arm companion reconnect: $e');
    }
  }

  /// How long a companion radio change waits for a dropped companion to
  /// come back before the change is reported failed.
  @visibleForTesting
  Duration companionReturnTimeout = const Duration(seconds: 20);

  /// Test seam: timeout for the first `tempradio` arm attempt on the live
  /// channel, before the temporary-channel retry. Null derives it from
  /// the live route's CLI timing.
  @visibleForTesting
  Duration? tempArmFirstTimeout;

  Future<void> _refreshAfterReconnect(RadioLink link) async {
    // While an update is actively driving the radio/transfer, do not run
    // extra exchanges on the link: they would race the recovery path that is
    // waiting for this exact reconnect, and a failed contact fetch would
    // wipe the target's contact list mid-update. Once the flow settles the
    // normal screens refresh what they need.
    final activeFlow = updatePhase == UpdatePhase.probing ||
        updatePhase == UpdatePhase.comparing ||
        updatePhase == UpdatePhase.staging ||
        updatePhase == UpdatePhase.transferring ||
        updatePhase == UpdatePhase.applying ||
        updatePhase == UpdatePhase.verifying;
    if (activeFlow) return;
    final ParsedSelfInfo info;
    try {
      info = await link.selfInfo();
    } catch (_) {
      return; // Keep the last known facts; the link may have dropped again.
    }
    if (!identical(_link, link)) return;
    // A passive reconnect during a radio arm returns the companion on the
    // temporary preset. Never capture that as the companion's live preset:
    // _restoreRadioPlan owns putting it back and updating companionPreset.
    // Active flows returned above, so draining the stale queue and
    // refreshing contacts here cannot race an in-flight exchange.
    if (_restorePreset == null) _applySelfInfo(info);
    await _drainQueuedMessages();
    await _refreshContacts();
    if (identical(_link, link)) notifyListeners();
  }

  /// Switch the companion's path hashes to [mode] (2 = 3-byte). The routes
  /// it learns from its own floods use this size, and many repeaters drop
  /// 1-byte paths as ambiguous. Saved on the companion.
  Future<void> setCompanionPathHashMode(int mode) async {
    final link = _link;
    if (link == null) return;
    await link.setPathHashMode(mode);
    companionPathHashMode = mode;
    log_('companion path hashes set to ${mode + 1}-byte');
    notifyListeners();
  }

  Future<void> disconnect() async {
    await _disposeLink();
    notifyListeners();
  }

  /// Restore the companion link after a WiFi network switch or a dropped
  /// BLE/TCP link. Reconnecting preserves the target, selection, radio plan
  /// and manual route instead of disposing the session.
  Future<void> reconnect() {
    final running = _reconnectFuture;
    if (running != null) return running;
    late final Future<void> future;
    future = _reconnectImpl().whenComplete(() {
      if (identical(_reconnectFuture, future)) _reconnectFuture = null;
    });
    _reconnectFuture = future;
    return future;
  }

  Future<void> _reconnectImpl() async {
    // Release the superseded link before opening the replacement. For BLE
    // both links wrap the same BluetoothDevice and `disconnect()` is
    // device-wide: calling it on the old link after the new one connected
    // would tear the fresh GATT connection straight back down. It also
    // cancels any armed passive request so the two paths cannot race.
    final previous = _link;
    await _linkStateSub?.cancel();
    _linkStateSub = null;
    _link = null;
    _client = null;
    _flow = null;
    if (previous != null) {
      try {
        await previous.disconnect();
      } catch (_) {}
    }
    linkDown = true;
    notifyListeners();
    final device = _bleDevice;
    late final RadioLink link;
    try {
      if (transportKind == 'ble' && device != null) {
        final ble = BleDeviceLink(device: device);
        await ble.connect();
        link = ble;
      } else {
        link = tcpLinkFactory?.call(tcpHost, tcpPort) ??
            TcpDeviceLink(host: tcpHost, port: tcpPort);
        await link.connect();
      }
      // Adopt without disposing: the target and method must survive a
      // network switch.
      await _adoptLink(link);
    } catch (_) {
      linkDown = true;
      notifyListeners();
      rethrow;
    }
  }

  Future<void> _disposeLink() async {
    await _linkStateSub?.cancel();
    _linkStateSub = null;
    linkDown = false;
    try {
      await _link?.disconnect();
    } catch (_) {}
    _link = null;
    _client = null;
    _flow = null;
    connectionPhase = ConnectionPhase.disconnected;
    _contactsLoadGeneration++;
    _contactsRefreshInFlight = null;
    contacts = const [];
    contactsReportedTotal = null;
    contactsLoading = false;
    contactsError = null;
    target = null;
    nodeStatus = null;
    nodeInfo = null;
    nodePreset = null;
    nodeDutyCycle = null;
    radio2Enabled = null;
    radio2Status = null;
    radio2Preset = null;
    companionName = '';
    companionPreset = null;
    companionPathHashMode = null;
    manualRoutePath = '';
    // The saved plan survives a disconnect and re-derives the recovered
    // selection on the next sign-in; the in-memory facts must not, or
    // they would pose as a selection for whatever repeater comes next.
    _clearRecoveredSelection();
    _resetWifiFacts();
  }

  void _resetWifiFacts() {
    otaMethod = OtaMethod.lora;
    wifiOnlyMode = false;
    boardReply = null;
    stockBoardEnvironment = null;
    stockNrf52Environment = null;
    nrf52Environment = null;
    wifiLink = WifiLinkState.unknown;
    wifiSsid = null;
    verificationLevel = VerificationLevel.hash;
    clearWifiRun();
    clearBleRun();
    clearDfuRun();
  }

  Future<void> _refreshContacts() {
    final pending = _contactsRefreshInFlight;
    if (pending != null) return pending;
    final generation = ++_contactsLoadGeneration;
    late final Future<void> future;
    future = _loadContacts(generation).whenComplete(() {
      if (identical(_contactsRefreshInFlight, future)) {
        _contactsRefreshInFlight = null;
      }
    });
    _contactsRefreshInFlight = future;
    return future;
  }

  Future<void> _loadContacts(int generation) async {
    contactsLoading = true;
    contactsError = null;
    notifyListeners();
    try {
      // A BLE companion can stream a large contact list slower than TCP; a
      // short fetch leaves the Repeater step empty on a busy link.
      final timeout = transportKind == 'ble'
          ? const Duration(seconds: 120)
          : const Duration(seconds: 10);
      final result = await _client?.listContacts(timeout: timeout);
      if (generation != _contactsLoadGeneration) return;
      contacts = result?.contacts ?? const [];
      contactsReportedTotal = result?.reportedTotal;
      if (contactsMissingCount > 0) {
        log_('contacts list short: companion reported '
            '${contactsReportedTotal!}, received ${contacts.length}');
      }
    } catch (e) {
      if (generation != _contactsLoadGeneration) return;
      // Keep the last good list; a transient fetch failure must not hide
      // repeaters the operator was already choosing from.
      contactsError = 'Could not load contacts from the companion.';
      log_('contacts list failed: $e');
    } finally {
      if (generation == _contactsLoadGeneration) {
        contactsLoading = false;
        notifyListeners();
      }
    }
  }

  Future<void> refreshContacts() => _refreshContacts();

  // ---------------- target selection ----------------

  /// Optional comma-separated DIRECT path hashes entered on the review screen
  /// (e.g. `c0ff, c0c0`). Empty keeps the saved contact path or zero-hop.
  String manualRoutePath = '';

  String? manualRouteError;

  void setManualRoutePath(String value) {
    manualRoutePath = value;
    manualRouteError = null;
    if (value.trim().isNotEmpty) {
      try {
        OtaRoute.parsePathList(value);
      } catch (e) {
        manualRouteError = '$e';
      }
    }
    notifyListeners();
  }

  /// Add a manual target by hex public key (for nodes not in contacts).
  /// [pubkeyHex] must be 64 hex chars. The pseudo-contact has no saved
  /// path; routing falls back to whatever DIRECT route the companion
  /// decides, which for zero-hop neighbours is direct.
  Contact? addManualTarget(String pubkeyHex, {String name = 'manual target'}) {
    final hex = pubkeyHex.trim().toLowerCase().replaceAll(RegExp(r'\s'), '');
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(hex)) return null;
    final contact = Contact(
        publicKey: hexToBytes(hex), name: name, advType: advTypeRepeater);
    target = contact;
    _resetNodeFacts();
    notifyListeners();
    return contact;
  }

  /// Everything that described the previously checked node. Changing target
  /// must drop it: a diff against another node's running image is worse than
  /// none.
  void _resetNodeFacts() {
    nodeStatus = null;
    nodeInfo = null;
    nodePreset = null;
    nodeDutyCycle = null;
    radio2Enabled = null;
    radio2Status = null;
    radio2Preset = null;
    clearComparison();
    _radioPresetAuto = true;
    manualRoutePath = '';
    manualRouteError = null;
    probeError = null;
    probeTimedOut = false;
    // A recovered selection belongs to the previous repeater's staged
    // image; it must never pose as a selection for the new target.
    _clearRecoveredSelection();
    _resetWifiFacts();
  }

  void selectTarget(Contact contact) {
    target = contact;
    _resetNodeFacts();
    notifyListeners();
  }

  /// Admin login + `ota status` + the capability handshake and radio facts.
  /// Populates [nodeStatus] on success; [probeError] carries the device/app
  /// error on failure.
  ///
  /// [password] may be empty: the repeater treats a blank login as "is this
  /// key already in my ACL?", so a companion whose key is an admin needs no
  /// password at all.
  Future<void> probe({String? password}) async {
    final t = target;
    final flow = _flow;
    if (t == null || flow == null) return;
    final secret = password ?? adminPassword;
    probing = true;
    probeError = null;
    probeTimedOut = false;
    notifyListeners();
    try {
      // With no saved route the sign-in floods, and the reads after it may
      // too until the companion learns a route: scope the whole probe.
      // Direct sends ignore the scope, so this is harmless once a route
      // has been learned.
      await _withFloodScope(!t.hasDirectRoute, () async {
        final status = await flow.probe(t, secret);
        nodeStatus = status;
        // The handshake confirms the node's board and capabilities, but a node
        // without it can still take a WiFi update.
        // Slow narrow presets and multi-hop routes need longer than the 2 s
        // default, so derive the wait from the companion preset and the
        // contact's stored path before asking.
        final timing = await _timingFor(t);
        nodeInfo = nodeStatus == null
            ? null
            : await flow.tryNodeInfo(t, timing: timing);
        wifiOnlyMode = status == null;
        if (status == null) {
          final board = (await _cliQuiet(t, 'board', timing: timing))?.trim();
          boardReply = board == null || board.isEmpty ? null : board;
          stockBoardEnvironment = boardReply == null
              ? null
              : esp32EnvironmentForBoard(boardReply!, knownEnvironments);
          stockNrf52Environment = boardReply == null
              ? null
              : nrf52EnvironmentForBoard(boardReply!, knownEnvironments);
          probeError = 'This firmware does not speak the ota CLI. '
              'A WiFi update may be available for ESP32 boards, or '
              'Bluetooth DFU for nRF52 boards.';
        } else {
          if (nodeStatus!.state == OtaPhase.unsupported) {
            probeError = otaUnsupportedSlotMessage;
          }
          // The radio facts are only needed for the off-mesh transfer options;
          // old firmware answers neither, and neither query makes the probe fail.
          final radio = await _cliQuiet(t, 'get radio', timing: timing);
          nodePreset = radio == null ? null : LoRaPreset.parse(radio);
          nodeDutyCycle = await _readNodeDutyCycle(t, timing: timing);
          radio2Status = await _cliQuiet(t, 'radio2 status', timing: timing);
          // The fork reports `preset=f,bw,sf,cr` on every status line, including
          // `off; paused`. Older firmware omits it — then the operator enters it.
          final presetField = RegExp(r'(?:^|;)\s*preset=([^;]+)')
              .firstMatch(radio2Status ?? '');
          radio2Preset = presetField == null
              ? null
              : LoRaPreset.parse(presetField.group(1)!);
          final radio2 = radio2Status?.trim().toLowerCase();
          radio2Enabled = radio2 == null
              ? null
              : (radio2.startsWith('on')
                  ? true
                  : radio2.startsWith('off')
                      ? false
                      : null);
          _prefillRadioPlan();
          // DFU eligibility needs the board too (read-only, like get radio).
          final board = (await _cliQuiet(t, 'board', timing: timing))?.trim();
          boardReply = board == null || board.isEmpty ? null : board;
          nrf52Environment = boardReply == null
              ? null
              : nrf52EnvironmentForBoard(boardReply!, knownEnvironments);
          // Observer builds answer these read-only questions. Nothing here
          // starts WiFi or opens the update page.
          if (nodeInfo?.supportsOnlineFetch == true) {
            wifiLink = parseWifiStatus(await _cliQuiet(t, 'get wifi.status'));
            if (wifiLink != WifiLinkState.connected) {
              wifiSsid = parseWifiSsid(await _cliQuiet(t, 'get wifi.ssid'));
            }
          }
          // A repeater that already holds a verified staged image (a
          // download finished, then the connection was lost) is not a dead
          // end: surface it as ready to apply instead of letting the next
          // attempt discard it as stale. Only a size we know, from the
          // current selection or a saved download plan for this repeater,
          // may match, and never while an update is running here.
          final savedPlan = resumePlan;
          final fetchPlanForNode = savedPlan != null &&
                  savedPlan.onlineFetch &&
                  savedPlan.targetPublicKeyHex.toLowerCase() ==
                      t.publicKeyHex.toLowerCase()
              ? savedPlan
              : null;
          final planForNode = fetchPlanForNode != null &&
                  fetchPlanForNode.imageSize == status.size
              ? fetchPlanForNode
              : null;
          // A saved download plan for this repeater says what its staged
          // image is. A selection with a different SHA-256 is a different
          // image, even at the same size, and must not be offered it.
          final selectionSha = selectedSha256;
          final contradictingSelection = planForNode != null &&
              selectionSha != null &&
              selectionSha.toLowerCase() !=
                  planForNode.imageSha256.toLowerCase();
          // With such a plan saved, only its own size may match: a staging
          // of another size is not the planned image, whatever the current
          // selection happens to weigh.
          final knownSize = fetchPlanForNode != null
              ? planForNode?.imageSize
              : selectedImageSize;
          if (status.state == OtaPhase.ready &&
              knownSize != null &&
              knownSize > 0 &&
              knownSize == status.size &&
              !contradictingSelection &&
              (updatePhase == UpdatePhase.idle ||
                  updatePhase == UpdatePhase.failed ||
                  updatePhase == UpdatePhase.readyToApply)) {
            if (planForNode != null &&
                selectedAsset == null &&
                selectedLibraryEntry == null &&
                _selectedImage == null) {
              _setRecoveredSelection(planForNode);
              setOtaMethod(OtaMethod.onlineFetch);
            }
            updatePhase = UpdatePhase.readyToApply;
            log_('the repeater already holds a verified staged image '
                'ready to apply');
          }
          // A new node needs a fresh comparison against its own running image.
          if (_selectedImage != null) clearComparison();
        }
      });
    } catch (e) {
      nodeStatus = null;
      nodeInfo = null;
      nodePreset = null;
      nodeDutyCycle = null;
      radio2Enabled = null;
      radio2Status = null;
      radio2Preset = null;
      _resetWifiFacts();
      probeTimedOut = e is CompanionTimeoutException;
      probeError = '$e';
    } finally {
      probing = false;
      notifyListeners();
    }
  }

  /// Clear the companion's saved route to the target and sign in again by
  /// flood.
  ///
  /// A repeater answers a direct sign-in on the route it last learned back
  /// to this companion. When a relay on that route has gone (moved, switched
  /// off, renamed), every reply is lost and sign-in times out even though the
  /// request arrives. A flood sign-in makes the repeater forget that route
  /// and send a fresh one back with its reply, and the companion learns the
  /// route to the repeater from it. Costs one flooded request.
  Future<void> findNewRoute() async {
    final t = target;
    final link = _link;
    if (t == null || link == null || probing) return;
    findingRoute = true;
    notifyListeners();
    try {
      // Keep the old route: if the flood sign-in also goes unanswered,
      // put it back rather than leave the repeater unreachable.
      final oldPathLen = t.outPathLen;
      final oldPath = Uint8List.fromList(t.outPath);
      final oldManualRoute = manualRoutePath;
      log_('clearing the saved route to ${t.name} and signing in by flood');
      await link.setContactPath(t, path: const [], encodedPathLen: -1);
      t
        ..outPathLen = -1
        ..outPath = Uint8List(0);
      manualRoutePath = '';
      await probe();
      // Pick up the route the companion learned from the reply.
      await _refreshContacts();
      final learned = _contactFor(t.publicKeyHex);
      if (nodeStatus != null && learned != null && learned.hasDirectRoute) {
        t
          ..outPathLen = learned.outPathLen
          ..outPath = learned.outPath;
        log_('new route to ${t.name}: '
            '${PathUtils.getHashCount(learned.outPathLen)} hop(s)');
      } else if (nodeStatus == null && oldPathLen >= 0) {
        await link.setContactPath(t, path: oldPath, encodedPathLen: oldPathLen);
        t
          ..outPathLen = oldPathLen
          ..outPath = oldPath;
        manualRoutePath = oldManualRoute;
        log_('no answer by flood either; the saved route was restored');
      } else if (learned != null) {
        log_('no route learned to ${t.name} yet');
      }
    } catch (e) {
      probeError = 'Could not clear the saved route: $e';
    } finally {
      findingRoute = false;
      notifyListeners();
    }
  }

  /// A CLI read on the checked node that is allowed to fail (old firmware,
  /// a command the role does not expose). Returns null on any error.
  ///
  /// Read-only and idempotent, so a timeout is retried once: on slow
  /// multi-hop routes a single lost datagram should not erase the fact.
  Future<String?> _cliQuiet(Contact t, String command,
      {RouteTimingPolicy? timing}) async {
    final timeout = timing?.cliTimeout();
    try {
      return await _flow!.client.remoteCli(t, command,
          timeout: timeout ?? const Duration(seconds: 45));
    } on CompanionTimeoutException {
      try {
        return await _flow!.client.remoteCli(
          t,
          command,
          timeout: timeout ?? const Duration(seconds: 45),
        );
      } catch (_) {
        return null;
      }
    } catch (_) {
      return null;
    }
  }

  /// The node's duty-cycle limit as a fraction, from `get dutycycle`.
  Future<double?> _readNodeDutyCycle(Contact t,
      {RouteTimingPolicy? timing}) async {
    return parseNodeDutyCycle(
        await _cliQuiet(t, 'get dutycycle', timing: timing));
  }

  /// Read the node's duty cycle when this session does not have it.
  ///
  /// Sign-in (`probe`) is the only other reader, and its fact is in-memory
  /// only: a reconnect clears it, and a resume after an app restart never
  /// probed. Without it a resumed transfer silently paces by the
  /// companion's duty alone (50% where the node allows 10%), so the read
  /// repeats here, once the node is reachable on the transfer channel.
  /// Allowed to fail: old firmware keeps companion-only pacing.
  Future<void> _ensureNodeDutyCycle(Contact t) async {
    if (nodeDutyCycle != null) return;
    final duty = await _readNodeDutyCycle(t, timing: await _timingFor(t));
    if (duty != null) nodeDutyCycle = duty;
  }

  /// Timing for the live-mesh path to [t]: companion preset (the same mesh
  /// as the node for a live transfer) plus the stored DIRECT hop count.
  ///
  /// An armed off-mesh plan is zero-hop on the plan preset, but only once
  /// the radios have actually moved (`_radioMoved`); before arming (probe,
  /// resume checks) the live mesh is the truth, whatever plan was selected.
  Future<RouteTimingPolicy?> _timingFor(Contact t,
      {bool zeroHop = false}) async {
    final link = _link;
    final armed = _radioMoved;
    final planned = armed && radioPlan.usesRadio ? radioPlan.preset : null;
    final preset = planned ?? nodePreset ?? companionPreset;
    final zero = zeroHop || armed;
    // Duty-aware pacing: floor the op spacing at the sustained TX budget
    // the companion reports, so a low-duty (e.g. UK 10%) companion/relay
    // queue never builds into the retry snowball. The target node's own
    // duty (when its duty cycle was read) limits it further.
    // Unreadable tuning (old firmware, fakes) keeps the legacy spacing.
    double? duty;
    if (link != null) {
      try {
        duty = effectivePacingDutyCycle(
          await link.tuningParams(),
          nodeDutyCycle: nodeDutyCycle,
          zeroHop: zero || policyIsZeroHop(t, null),
        );
      } catch (_) {}
    }
    try {
      if (preset != null) {
        return RouteTimingPolicy.fromContact(
          contact: t,
          radioParams: _paramsFor(preset),
          zeroHop: zero,
          dutyCycle: duty,
        );
      }
      if (link == null) return null;
      final params = await link.radioParams();
      return RouteTimingPolicy.fromContact(
        contact: t,
        radioParams: params,
        zeroHop: zero,
        dutyCycle: duty,
      );
    } catch (_) {
      return null;
    }
  }

  /// The channel facts a pasted transfer log is triaged by, as one log
  /// line: preset, route, derived pacing, and the node's running version.
  /// Null when there is no timing to describe.
  @visibleForTesting
  String? channelLogLine(RouteTimingPolicy? timing) {
    if (timing == null) return null;
    final preset = LoRaPreset(
      frequencyHz: timing.radioParams.frequencyHz,
      bandwidthHz: timing.radioParams.bandwidthHz,
      spreadingFactor: timing.radioParams.spreadingFactor,
      codingRate: timing.radioParams.codingRate,
    );
    final route = timing.flooded
        ? 'flooded'
        : (timing.hops ?? 0) == 0
            ? 'direct'
            : '${timing.hops} hop(s)';
    final duty = timing.dutyCycle;
    final nodeDuty = nodeDutyCycle;
    final dutyText = duty == null
        ? ''
        : ', pacing duty ${(duty * 100).round()}%'
            '${nodeDuty == null ? '' : ' (node duty ${(nodeDuty * 100).round()}%)'}';
    final info = nodeInfo;
    return 'channel: ${preset.label}, $route, '
        'spacing ${timing.opSpacing(payloadBytes: otaMaxPayload).inMilliseconds} ms, '
        'window ${timing.windowSizeFor(payloadBytes: otaMaxPayload)}'
        '$dutyText'
        '${info == null ? '' : ', running ${info.runningVersion}'}';
  }

  // ---------------- firmware selection ----------------

  Future<void> loadCatalog({bool forceRefresh = false}) async {
    catalogLoading = true;
    catalogError = null;
    notifyListeners();
    try {
      final source = await _openSource();
      catalog = await source.catalog(
        forceRefresh: forceRefresh && !offlineMode,
        cacheOnly: offlineMode,
      );
    } catch (e) {
      // Offline with no cache is not an error: the GitHub tab shows what
      // this device holds.
      if (!offlineMode) catalog = null;
      catalogError = offlineMode
          ? 'Offline: no cached release list. Downloaded versions are '
              'shown in the GitHub tab.'
          : '$e';
    } finally {
      catalogLoading = false;
      notifyListeners();
    }
  }

  void setReleaseTrack(ReleaseTrack track) {
    releaseTrack = track;
    notifyListeners();
  }

  /// Every build environment the app can name (from the catalog and the
  /// library). Board detection maps the node's target id back into this set.
  Set<String> get knownEnvironments {
    final out = <String>{};
    for (final release in catalog?.releases ?? const <FirmwareRelease>[]) {
      for (final asset in release.appImages) {
        out.add(asset.env);
      }
    }
    for (final entry in libraryEntries) {
      if (entry.env != customEnvironment && entry.env != 'unknown') {
        out.add(entry.env);
      }
    }
    return out;
  }

  /// The environment whose build id is [targetId], if the app knows that
  /// environment's name. The node reports the id only (`sha256(env)[0..3]`),
  /// so this is the inverse lookup the picker needs.
  String? environmentForTargetId(int targetId) {
    final envs = knownEnvironments.toList()..sort();
    for (final env in envs) {
      if (targetIdForEnvironment(env) == targetId) return env;
    }
    return null;
  }

  /// The board the checked node runs, as far as the app can tell. Null when
  /// the node did not answer the handshake or its build is not in the catalog
  /// or library (a custom build).
  String? get detectedBoard {
    final info = nodeInfo;
    if (info == null) return null;
    return environmentForTargetId(info.targetId);
  }

  Future<void> refreshLibrary() async {
    final lib = await _openLibrary();
    libraryEntries = await lib.list();
    notifyListeners();
  }

  /// The releases for the selected track with an image built for [env], newest
  /// first. Null [env] shows everything — used when there is no node to scope
  /// against (the standalone library). A release with no image for the node's
  /// board is hidden rather than shown and refused later.
  List<FirmwareRelease> visibleReleasesFor(String? env) {
    final dev = releaseTrack == ReleaseTrack.dev;
    final out = (catalog?.releases ?? const <FirmwareRelease>[])
        .where((r) => r.isDevTrack == dev)
        .where((r) => env == null || r.appImages.any((a) => a.env == env))
        .toList()
      ..sort((a, b) => b.publishedAt.compareTo(a.publishedAt));
    return out;
  }

  /// The image of [release] built for [env], or null when it has none.
  FirmwareAsset? assetForEnvironment(FirmwareRelease release, String? env) {
    if (env == null) return null;
    for (final asset in release.appImages) {
      if (asset.env == env) return asset;
    }
    return null;
  }

  /// Select a GitHub asset and load (download) its bytes.
  Future<void> selectAsset(FirmwareAsset asset) async {
    selectedAsset = asset;
    selectedLibraryEntry = null;
    selectedBoardOverride = null;
    needsBoardForImage = false;
    _clearRecoveredSelection();
    _selectedImage = null;
    clearComparison();
    imageLoading = true;
    imageError = null;
    notifyListeners();
    try {
      // A version saved for offline use is already on disk; selecting it must
      // never reach GitHub (the field has no signal).
      final cached = libraryEntryForAsset(asset);
      if (cached != null) {
        final lib = await _openLibrary();
        _selectedImage = await lib.read(cached);
        selectedLibraryEntry = cached;
        return;
      }
      if (offlineMode) {
        throw StateError(
            'offline: save this version for offline use before selecting it');
      }
      final bytes = await (await _openSource()).downloadAsset(asset);
      _selectedImage = bytes;
      final entry = await _importImage(
        bytes,
        env: asset.env,
        version: asset.version,
        origin: 'github',
        fileName: asset.name,
      );
      selectedLibraryEntry = entry;
    } catch (e) {
      imageError = '$e';
      _selectedImage = null;
    } finally {
      imageLoading = false;
      notifyListeners();
    }
  }

  /// The library image for [asset], matched by its file name or (when the
  /// release publishes sums) its SHA-256.
  LibraryEntry? libraryEntryForAsset(FirmwareAsset asset) {
    for (final entry in libraryEntries) {
      if (entry.fileName == asset.name) return entry;
      if (asset.sha256 != null && entry.sha256 == asset.sha256) return entry;
    }
    return null;
  }

  /// Why the last release download saved nothing, or null when it was
  /// already saved. Drives the picker's feedback instead of calling every
  /// zero-save attempt "already saved".
  String? releaseDownloadProblem;

  /// Save every image of [release] for offline use — all boards, so the
  /// device carries a complete version rather than a per-device guess.
  /// Returns how many images were newly saved.
  Future<int> downloadReleaseToLibrary(FirmwareRelease release) async {
    releaseDownloadProblem = null;
    if (offlineMode) {
      releaseDownloadProblem = 'Offline mode. Go online to download a version.';
      log_('offline mode: go online to download a version');
      return 0;
    }
    if (downloadingReleaseTag != null) {
      releaseDownloadProblem =
          'Another version is still downloading. Wait for it to finish.';
      return 0;
    }
    final total = release.appImages.length;
    if (total == 0) {
      releaseDownloadProblem = '${release.tag} has no images for this app.';
      return 0;
    }
    final missing = release.appImages
        .where((a) => libraryEntryForAsset(a) == null)
        .toList();
    if (missing.isEmpty) {
      log_('${release.tag} was already saved for offline use');
      return 0;
    }
    downloadingReleaseTag = release.tag;
    notifyListeners();
    var saved = 0;
    try {
      final source = await _openSource();
      for (final asset in missing) {
        final bytes = await source.downloadAsset(asset);
        await _importImage(
          bytes,
          env: asset.env,
          version: asset.version,
          origin: 'github',
          fileName: asset.name,
        );
        saved++;
        notifyListeners();
      }
      log_(saved == 0
          ? '${release.tag} was already saved for offline use'
          : 'saved ${release.tag} for offline use ($saved image(s))');
    } catch (e) {
      releaseDownloadProblem = saved == 0
          ? 'Saving ${release.tag} failed. Check your connection and try again.'
          : 'Saving ${release.tag} stopped after $saved image(s). Try again.';
      log_('saving ${release.tag} failed after $saved image(s): $e');
    } finally {
      downloadingReleaseTag = null;
      notifyListeners();
    }
    return saved;
  }

  /// Downloaded GitHub versions, newest first: the offline view. Imported
  /// `.bin` files are deliberately not grouped here — they are their own
  /// list ([importedEntries]); only images fetched from releases appear.
  /// A version is "complete" when the catalog says every asset of that
  /// release is here.
  List<OfflineVersion> get offlineVersions {
    final byVersion = <String, List<LibraryEntry>>{};
    for (final entry in libraryEntries) {
      if (entry.origin != 'github') continue;
      byVersion.putIfAbsent(entry.version, () => []).add(entry);
    }
    final releasesByVersion = <String, FirmwareRelease>{};
    for (final release in catalog?.releases ?? const <FirmwareRelease>[]) {
      for (final asset in release.appImages) {
        releasesByVersion.putIfAbsent(asset.version, () => release);
      }
    }
    final out = <OfflineVersion>[];
    for (final group in byVersion.entries) {
      final release = releasesByVersion[group.key];
      final entries = group.value..sort((a, b) => a.env.compareTo(b.env));
      final complete = release != null &&
          release.appImages.every((a) => libraryEntryForAsset(a) != null);
      out.add(OfflineVersion(
        version: group.key,
        tag: release?.tag,
        entries: entries,
        complete: complete,
        known: release != null,
        isDev: release?.isDevTrack ?? group.key.contains('-dev.'),
        totalAssets: release?.appImages.length ?? entries.length,
      ));
    }
    out.sort((a, b) => b.entries.first.added.compareTo(a.entries.first.added));
    return out;
  }

  /// Imported `.bin` files, newest first — the custom/local half of the
  /// library. Identity is the SHA-256, so an imported image is an update
  /// candidate exactly like a downloaded one. It is never used as a local
  /// diff base: the repeater hashes its own running image.
  List<LibraryEntry> get importedEntries =>
      libraryEntries.where((e) => e.origin != 'github').toList()
        ..sort((a, b) => b.added.compareTo(a.added));

  /// Save just [asset] to the library (the standalone library manager's
  /// download). Returns 1 when newly saved, 0 when already present,
  /// refused (offline) or failed.
  Future<int> downloadAssetToLibrary(FirmwareAsset asset) async {
    if (offlineMode) return 0;
    if (downloadingReleaseTag != null) return 0;
    if (libraryEntryForAsset(asset) != null) return 0;
    try {
      final source = await _openSource();
      final bytes = await source.downloadAsset(asset);
      await _importImage(
        bytes,
        env: asset.env,
        version: asset.version,
        origin: 'github',
        fileName: asset.name,
      );
      return 1;
    } catch (e) {
      log_('saving ${asset.name} failed: $e');
      return 0;
    }
  }

  /// Delete [entries] from the library and repair any selection that pointed
  /// at them: the selected image is dropped rather than left dangling.
  Future<void> deleteLibraryEntries(Iterable<LibraryEntry> entries) async {
    final list = entries.toList();
    if (list.isEmpty) return;
    final removed = list.map((e) => e.id).toSet();
    final lib = await _openLibrary();
    for (final entry in list) {
      await lib.delete(entry);
    }
    if (selectedLibraryEntry != null &&
        removed.contains(selectedLibraryEntry!.id)) {
      selectedLibraryEntry = null;
      selectedAsset = null;
      selectedBoardOverride = null;
      needsBoardForImage = false;
      _clearRecoveredSelection();
      _selectedImage = null;
      clearComparison();
      imageError = null;
    }
    await refreshLibrary();
    notifyListeners();
  }

  Future<LibraryEntry> _importImage(
    Uint8List bytes, {
    required String env,
    required String version,
    required String origin,
    String? fileName,
  }) async {
    final lib = await _openLibrary();
    final entry = await lib.importBytes(
      bytes,
      env: env,
      version: version,
      origin: origin,
      fileName: fileName,
    );
    libraryEntries = await lib.list();
    notifyListeners();
    return entry;
  }

  /// Import a `.bin` as a library entry. Used for custom builds and for the
  /// "the file this node already has" base: the name is only metadata, the
  /// SHA-256 is the identity.
  Future<LibraryEntry> importLocalImage(
    Uint8List bytes, {
    required String fileName,
    String? env,
    String? version,
  }) =>
      _importImage(
        bytes,
        env: env ?? customEnvironment,
        version: version ?? _versionFromFileName(fileName),
        origin: 'import',
        fileName: fileName,
      );

  /// Select a library entry for install (offline mode, or a custom `.bin`).
  Future<void> selectLibraryEntryForUpdate(LibraryEntry entry) async {
    selectedLibraryEntry = entry;
    selectedAsset = null;
    selectedBoardOverride = null;
    needsBoardForImage = false;
    _clearRecoveredSelection();
    _selectedImage = null;
    clearComparison();
    imageLoading = true;
    imageError = null;
    notifyListeners();
    try {
      final lib = await _openLibrary();
      _selectedImage = await lib.read(entry);
      // A renamed `.bin` has no board in its name. The node's own handshake is
      // the only authority; retry it with a longer timeout, then ask the
      // operator rather than guessing from a file name or a hash.
      if (nodeInfo == null &&
          (entry.env == customEnvironment || entry.env == 'unknown')) {
        if (!await retryNodeInfo()) needsBoardForImage = true;
        notifyListeners();
      }
    } catch (e) {
      imageError = '$e';
      _selectedImage = null;
    } finally {
      imageLoading = false;
      notifyListeners();
    }
  }

  /// Tier 1 bonus path: when the exact running image is on this device (or
  /// one download away), plan the delta locally and skip the hundred
  /// exchanges of the repeater-side comparison. Strictly best-effort: every
  /// miss, mismatch or failure returns null and the caller runs Tier 0
  /// byte-for-byte as before. One fresh OP_INFO exchange still verifies
  /// that the node's running SHA-256 is the base we planned against —
  /// OP_INFO is answered by every OTA node in every state, so this path
  /// needs no block-hash support from the node. A stop pressed during
  /// the (possibly downloading) base search or the freshness check is
  /// honoured with [UpdateComparisonCancelledException], never fallen
  /// through to staging.
  Future<RemoteDiffResult?> _localPlanWhileArmed(
      Contact t, Uint8List image) async {
    void throwIfCancelled() {
      if (_compareCancelled) {
        throw const UpdateComparisonCancelledException();
      }
    }

    throwIfCancelled();
    final info = nodeInfo;
    if (info == null || !info.supportsDelta) return null;
    if (info.runningSha256.every((b) => b == 0)) return null;
    if (_link == null || _flow == null) return null;
    final flow = _flow!;
    final oracle = _oracle();
    Uint8List? base;
    try {
      base = await oracle.findBaseImage(
        nodeInfo: info,
        env: environmentForTargetId(info.targetId),
        log: log_,
      );
    } catch (_) {
      throwIfCancelled();
      return null;
    }
    throwIfCancelled();
    if (base == null) return null;
    clearComparison();
    comparing = true;
    notifyListeners();
    try {
      final timing = await _timingFor(t);
      throwIfCancelled();
      OtaNodeInfo? fresh;
      for (var attempt = 0;
          attempt < nodeInfoAttempts && fresh == null;
          attempt++) {
        fresh = await flow.tryNodeInfo(
          t,
          timeout: nodeInfoRetryTimeout,
          timing: timing,
        );
        throwIfCancelled();
      }
      if (fresh == null) return null;
      if (!_sameBytes(fresh.runningSha256, info.runningSha256)) {
        log_('local base no longer matches the repeater: '
            'comparing on the repeater');
        return null;
      }
      nodeInfo = fresh;
      final node = RunningImageInfo(
        size: base.length,
        segments: const [],
        sha256: fresh.runningSha256,
      );
      final RemoteDiffResult result;
      try {
        result = oracle.planDiff(base: base, image: image, node: node);
      } catch (_) {
        return null;
      }
      throwIfCancelled();
      remoteDiff = result;
      diffIsLocalPlan = true;
      diffBaseImage = base;
      return result;
    } finally {
      comparing = false;
      notifyListeners();
    }
  }

  static bool _sameBytes(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// Ask the node to hash ranges of its running image and derive the op
  /// stream. Called from [runUpdate] *after* the radio plan is armed, so the
  /// comparison's REQ/RESPONSE traffic uses the channel the operator chose.
  /// Nothing is staged here; a stop leaves the radios to be restored by
  /// runUpdate's finally block.
  Future<RemoteDiffResult> _compareWhileArmed(
      Contact t, Uint8List image) async {
    final link = _link;
    if (link == null) throw StateError('no link for the comparison');
    final factory = comparisonFactory;
    if (factory != null) {
      clearComparison();
      comparing = true;
      notifyListeners();
      try {
        final result = await factory(image);
        remoteDiff = result;
        return result;
      } finally {
        comparing = false;
        _compareCancelled = false;
        notifyListeners();
      }
    }
    // Tier 1 first (best effort, no picker): a verified local base plans
    // the delta here and skips the repeater comparison entirely, including
    // its block-hash requirement. A miss runs Tier 0 below unchanged. A
    // stop during Tier 1 is a cancellation, not a miss.
    RemoteDiffResult? local;
    try {
      local = await _localPlanWhileArmed(t, image);
    } on UpdateComparisonCancelledException {
      _compareCancelled = false;
      comparing = false;
      notifyListeners();
      rethrow;
    }
    if (local != null) return local;
    await ensureComparable();
    clearComparison();
    comparing = true;
    notifyListeners();
    final timing = await _timingFor(t);
    final client = BlockHashClient(
      link: link,
      contact: t,
      timeout: const Duration(seconds: 10),
      // A comparison is dozens of exchanges. Over a relay that loses one
      // reply in three, three tries each fail the whole comparison far too
      // often; eight make a lost exchange about 1 in 3000.
      retries: comparisonRetries,
      timing: timing,
    );
    try {
      final result = await computeRemoteDiff(
        client: client,
        image: image,
        onProgress: (p) {
          compareProgress = p;
          notifyListeners();
        },
        shouldCancel: () => _compareCancelled,
        onBoundary: () => _renewTempRadioIfNeeded(t),
      );
      remoteDiff = result;
      return result;
    } on RemoteDiffException catch (e) {
      if (_compareCancelled) {
        throw const UpdateComparisonCancelledException();
      }
      compareError = e.message;
      throw UpdateFlowException('compare failed: ${e.message}');
    } catch (e) {
      compareError = '$e';
      throw UpdateFlowException('compare failed: $e');
    } finally {
      comparing = false;
      _compareCancelled = false;
      notifyListeners();
    }
  }

  /// Environment of the current selection (asset env or library env, with a
  /// board chosen by the operator as the fallback for a custom `.bin`).
  String? get selectedEnvironment {
    final asset = selectedAsset;
    if (asset != null) return asset.env;
    final entry = selectedLibraryEntry;
    if (entry != null) return selectedBoardOverride ?? entry.env;
    final recoveredTargetId = _recoveredTargetId;
    if (recoveredTargetId != null) {
      return environmentForTargetId(recoveredTargetId);
    }
    return null;
  }

  /// Give the handshake another, longer chance before asking the operator to
  /// name the board. Sign-in's 2 s probe is often too short over a mesh, and
  /// the node's own target id is better than any guess from a file name.
  Future<bool> retryNodeInfo({int attempts = nodeInfoAttempts}) async {
    final t = target;
    final flow = _flow;
    if (t == null || flow == null) return false;
    final timing = await _timingFor(t);
    for (var i = 1; i <= attempts; i++) {
      final info = await flow.tryNodeInfo(
        t,
        timeout: nodeInfoRetryTimeout,
        timing: timing,
      );
      if (info != null) {
        nodeInfo = info;
        notifyListeners();
        return true;
      }
      if (i < attempts) log_('capability check: no answer, asking again');
    }
    return false;
  }

  /// Tries of the capability handshake (OP_INFO) before an update gives up.
  /// Over a lossy relay one reply in three can be lost outright, so a single
  /// retry fails far too often.
  static const int nodeInfoAttempts = 3;

  /// Tries per comparison exchange (block-hash request) before it fails.
  static const int comparisonRetries = 8;

  /// Wait for each capability handshake try (raised by route timing).
  @visibleForTesting
  Duration nodeInfoRetryTimeout = const Duration(seconds: 8);

  /// Make sure the target can hash its running image for the comparison.
  /// A node that never answered is retried; one that answered without the
  /// feature is refused. The two failures get different messages: "no
  /// answer" is a radio problem, not a firmware one.
  @visibleForTesting
  Future<void> ensureComparable() async {
    if (blockHashSupported) return;
    if (nodeInfo == null && !await retryNodeInfo()) {
      throw UpdateFlowException(
          'No answer from the repeater to the capability check after '
          '$nodeInfoAttempts tries. The link is probably losing packets: '
          'try again, or pick a stronger route.');
    }
    if (!blockHashSupported) {
      throw UpdateFlowException(
          'This repeater does not support comparing its running image. '
          'Update its firmware over USB first.');
    }
  }

  /// Use [env] as the board of the selected image for this session.
  Future<void> setSelectedBoard(String env) async {
    selectedBoardOverride = env;
    needsBoardForImage = false;
    notifyListeners();
  }

  /// Version of the current selection. Release versions are already the
  /// sha-free `v<version>` token, so this is also what the UI shows.
  String? get selectedVersion =>
      selectedAsset?.version ??
      selectedLibraryEntry?.version ??
      _recoveredVersion;

  /// Version token accepted by `ota fetch ver`. The firmware strips a leading
  /// `v` itself, but sending the bare token keeps the CLI reply readable.
  String? get selectedVersionToken {
    final version = selectedVersion;
    if (version == null) return null;
    return version.replaceFirst(RegExp(r'^[vV]'), '');
  }

  /// SHA-256 to hand to `ota fetch sha`. Release metadata wins; a SHA computed
  /// from the just-downloaded image is the fallback when no sums were
  /// published.
  String? get selectedSha256 {
    final published = selectedAsset?.sha256;
    if (published != null) {
      final hex = published.replaceFirst(RegExp(r'^sha256:'), '').toLowerCase();
      if (hex.length == 64) return hex;
    }
    if (_selectedImage != null) return bytesToHex(sha256List(_selectedImage!));
    final stored = selectedLibraryEntry?.sha256.toLowerCase();
    if (stored != null && stored.length == 64) return stored;
    if (_recoveredSha256 != null && _recoveredSha256!.length == 64) {
      return _recoveredSha256;
    }
    return null;
  }

  int? get selectedImageSize =>
      selectedAsset?.size ??
      selectedLibraryEntry?.size ??
      _selectedImage?.length ??
      _recoveredImageSize;

  /// Online fetch builds its download URL from the repeater's own environment,
  /// so the selected image must be for that exact build.
  bool get onlineFetchBoardMatches {
    final env = selectedEnvironment;
    final info = nodeInfo;
    if (env == null || env == customEnvironment || info == null) return false;
    return targetIdForEnvironment(env) == info.targetId;
  }

  /// Online fetch asks the repeater to download a published release. A
  /// manually imported image is local bytes with no release behind it, so it
  /// must not offer that path. A GitHub asset, or a release image saved from
  /// GitHub, does.
  bool get onlineFetchSelectionIsRelease {
    final entry = selectedLibraryEntry;
    if (entry == null) return true;
    return entry.origin == 'github';
  }

  bool get onlineFetchReady =>
      onlineFetchSupported &&
      onlineFetchBoardMatches &&
      onlineFetchSelectionIsRelease &&
      selectedVersionToken != null &&
      selectedSha256 != null;

  /// The preset the node's live mesh runs on (falls back to the companion's —
  /// the same mesh when the update path works at all).
  LoRaPreset? get livePreset => nodePreset ?? companionPreset;

  // ---------------- radio plan ----------------

  void setRadioMode(RadioMode mode) {
    if (radioPlan.mode == mode) return;
    radioPlan = radioPlan.copyWith(mode: mode);
    radioPlanError = null;
    if (radioPlan.usesRadio && radioPlan.preset == null) {
      _radioPresetAuto = true;
      _prefillRadioPreset();
    }
    notifyListeners();
  }

  void setRadioPreset(LoRaPreset preset) {
    radioPlan = radioPlan.copyWith(preset: preset);
    _radioPresetAuto = false;
    radioPlanError = null;
    notifyListeners();
  }

  /// The reason the plan cannot start, or null. Recomputed on demand so the
  /// UI always reflects the live preset.
  String? get radioPlanProblem => radioPlan.error(primary: livePreset);

  /// A suggested preset for the current mode, or null for live-mesh mode.
  LoRaPreset? suggestedRadioPreset() {
    final live = livePreset;
    if (live == null || radioPlan.mode == RadioMode.liveMesh) return null;
    return radioPlan.mode == RadioMode.radio2
        ? RadioPlan.suggestRadio2(live)
        : RadioPlan.suggestTempRadio(live);
  }

  /// Reuse the node's own radio2 preset when it reported one; otherwise
  /// suggest a preset clear of the live band.
  void _prefillRadioPreset() {
    final live = livePreset;
    if (live == null) return;
    final reuse = radioPlan.mode == RadioMode.radio2 &&
        radio2Enabled == true &&
        radio2Preset != null;
    radioPlan = radioPlan.copyWith(
        preset: reuse
            ? radio2Preset
            : radioPlan.mode == RadioMode.radio2
                ? RadioPlan.suggestRadio2(live)
                : RadioPlan.suggestTempRadio(live));
  }

  /// Called after a successful probe: the node's preset is what the plan
  /// must clear.
  void _prefillRadioPlan() {
    if (!radioPlan.usesRadio) return;
    if (_radioPresetAuto || radioPlan.preset == null) _prefillRadioPreset();
  }

  /// The whole-image hash from the comparison, not a library match, decides
  /// equality.
  bool get selectedImageIsRunning => remoteDiff?.upToDate ?? false;

  /// Size of the chosen image. The amount to send is only known after the
  /// comparison on the Transfer screen.
  int? get estimatedTransferBytes => _selectedImage?.length;

  /// A compact label for the chosen image's size.
  String estimateLabel() {
    final bytes = estimatedTransferBytes;
    if (bytes == null) return 'size unknown';
    return bytes >= 1024 * 1024
        ? '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB'
        : '${(bytes / 1024).toStringAsFixed(0)} KB';
  }

  /// Wall time per op on a stock companion, in seconds.
  ///
  /// The node is deaf while each literal op is committed to flash, so the rate
  /// limiter is the node's flash write latency, not airtime: an airtime model
  /// is ~15x optimistic on real hardware (measured ~1.4–1.5 s per literal op:
  /// a 426 KB delta took ~1 hour on an expected ~4 minutes). Synchronous so a
  /// settings screen can compare modes while the user types.
  static const double estimateOpSeconds = 1.5;

  /// Transfer estimate in seconds for the selected image. [factor] scales for
  /// radio2 (it shares the radio, so ops cost roughly twice as long). [hops]
  /// stretches each op by its relay airtime on slow presets.
  int? estimateSecondsForPreset(LoRaPreset? preset,
      {double factor = 1.0, int? hops}) {
    final bytes = estimatedTransferBytes;
    if (preset == null || bytes == null || bytes <= 0) return null;
    // The literal size the transfer actually sends: the stock companion's
    // frame limit, not the on-air maximum (see wireOpsFor).
    final ops = (bytes / otaLiteralChunkForBinaryReq()).ceil() + 16;
    final policy = RouteTimingPolicy(
      radioParams: _paramsFor(preset),
      hops: hops ?? 0,
    );
    final spacing =
        policy.opSpacing(payloadBytes: otaMaxPayload).inMilliseconds / 1000.0;
    final perOp = spacing > estimateOpSeconds ? spacing : estimateOpSeconds;
    return (ops * perOp * factor).ceil();
  }

  /// Transfer estimate in seconds for [mode] at the current selection. The
  /// preset is the plan's (for off-mesh modes) or the live one.
  int? estimateSecondsForMode(RadioMode mode, {LoRaPreset? preset}) {
    final chosen = mode == RadioMode.liveMesh
        ? livePreset
        : (preset ?? radioPlan.preset ?? livePreset);
    final factor = mode == RadioMode.radio2 ? RadioPlan.radio2DutyFactor : 1.0;
    return estimateSecondsForPreset(chosen, factor: factor);
  }

  /// Transfer estimate in seconds at the preset the transfer will use, or
  /// null when the radio parameters are unavailable.
  Future<int?> estimateTransferSeconds() async {
    final image = _selectedImage;
    final link = _link;
    if (image == null || link == null) return null;
    try {
      final preset = radioPlan.usesRadio && radioPlan.preset != null
          ? radioPlan.preset
          : await _liveParams(link);
      final t = target;
      final hops = radioPlan.requiresZeroHop
          ? 0
          : t == null
              ? 0
              : _estimateHops(t);
      return estimateSecondsForPreset(
        preset,
        factor: radioPlan.estimateFactor,
        hops: hops,
      );
    } catch (_) {
      return null;
    }
  }

  Future<LoRaPreset> _liveParams(RadioLink link) async {
    final params = await link.radioParams();
    return LoRaPreset(
      frequencyHz: params.frequencyHz,
      bandwidthHz: params.bandwidthHz,
      spreadingFactor: params.spreadingFactor,
      codingRate: params.codingRate,
    );
  }

  RadioParams _paramsFor(LoRaPreset preset) => RadioParams(
        frequencyHz: preset.frequencyHz,
        bandwidthHz: preset.bandwidthHz,
        spreadingFactor: preset.spreadingFactor,
        codingRate: preset.codingRate,
      );

  // ---------------- update execution ----------------

  void requestCancel() {
    cancelRequested = true;
    notifyListeners();
  }

  /// Sleep for [duration] in short slices so a stop tap lands promptly
  /// instead of waiting out the poll interval.
  Future<void> _waitUnlessCancelled(Duration duration) async {
    final end = DateTime.now().add(duration);
    while (!cancelRequested) {
      final remaining = end.difference(DateTime.now());
      if (remaining <= Duration.zero) return;
      final step = remaining < const Duration(milliseconds: 100)
          ? remaining
          : const Duration(milliseconds: 100);
      await Future<void>.delayed(step);
    }
  }

  /// Upload the selected image through the repeater's built-in update page.
  /// The WiFi path was chosen on the Radio step, so `start ota` is the first
  /// command sent here and is never used for detection.
  Future<void> runWifiUpload({required String version}) async {
    final t = target;
    final flow = _flow;
    final image = _selectedImage;
    if (t == null || flow == null || image == null) {
      throw StateError('update not ready');
    }
    if (!wifiUploadSupported) {
      throw UpdateFlowException(
          'WiFi update is not available on this repeater');
    }
    cancelRequested = false;
    wifiProblem = null;
    wifiProgress = 0;
    updatePhase = UpdatePhase.staging;
    log_('opening the update page over WiFi');
    notifyListeners();

    final service = WifiOtaService(
      (command) => flow.client.remoteCli(t, command),
      client: wifiClientFactory ?? WifiOtaClient(),
    );
    late final Uri url;
    late final WifiIdentity identity;
    try {
      // A failed preflight keeps the URL: Retry must not open a second server.
      url = wifiOtaUrl ?? await service.startOta();
      wifiOtaUrl = url;
      identity = await service.identity(url);
      if (!identity.isEsp32) {
        throw const WifiOtaException(
            'This board does not report ESP32. WiFi update is for ESP32 only.');
      }
    } on WifiIdentityUnreachable {
      // The chosen path is not reachable from this device. Ask the operator
      // to join it; never switch to the other path behind their back.
      wifiPreflight = true;
      String? instruction;
      // The started URL is the authority: a node with stored credentials can
      // still fail over to its hotspot, and the fixed AP gateway is how that
      // fallback is recognized.
      if (wifiMode == WifiUploadMode.hotspot || url.host == wifiHotspotHost) {
        final connector = wifiConnectorFactory ??
            (Platform.isAndroid
                ? AndroidWifiConnector()
                : Platform.isIOS
                    ? const ManualWifiConnector()
                    : PlatformWifiConnector());
        final joined = await connector.join(wifiHotspotSsid);
        if (joined == WifiJoinResult.joined) {
          _hotspotConnector = connector;
          _hotspotJoined = true;
          try {
            // Bluetooth survives the WiFi switch; keep a healthy link rather
            // than disconnecting and reconnecting it. A TCP companion is on
            // the LAN and cannot come back until this phone leaves the AP.
            if (transportKind != 'ble' ||
                _link?.currentState != LinkState.connected) {
              await reconnect();
            }
          } catch (e) {
            instruction = 'The hotspot joined, but the companion link did not '
                'come back. Connect to the companion over Bluetooth, then '
                'retry.';
          }
          if (instruction == null) {
            try {
              identity = await service.identity(url);
            } on WifiOtaException catch (e) {
              instruction = '${e.friendly} Join the hotspot, then retry.';
            }
          }
        } else {
          instruction = joined == WifiJoinResult.denied
              ? 'The system refused the join. Allow nearby devices, then '
                  'retry.'
              : 'MeshCore-OTA was not found. Check that the repeater hotspot '
                  'is running, then retry.';
        }
      } else {
        instruction = 'Join the repeater\'s WiFi network on this device, then '
            'retry. The update page is only on that network.';
      }
      if (instruction != null) {
        // Do not leave the Android local-only hotspot binding active after a
        // failed preflight: GitHub/asset lookups fail until this is released.
        await _leaveHotspot();
        wifiProblem = instruction;
        updatePhase = UpdatePhase.failed;
        notifyListeners();
        throw UpdateFlowException(instruction);
      }
    } catch (e) {
      await _leaveHotspot();
      final message = e is WifiOtaException
          ? e.friendly
          : 'WiFi update could not start: $e';
      wifiProblem = message;
      updatePhase = UpdatePhase.failed;
      notifyListeners();
      throw UpdateFlowException(message);
    }

    wifiPreflight = false;
    if (wifiOpsSupported) {
      try {
        await _runWifiOpsTransfer(url);
        if (updatePhase == UpdatePhase.upToDate) await _leaveHotspot();
        return;
      } on UpdateComparisonCancelledException {
        await _leaveHotspot();
        rethrow;
      } on WifiOtaOpsException catch (e) {
        if (!e.notFound) {
          await _leaveHotspot();
          wifiProblem = e.friendly;
          updatePhase = UpdatePhase.failed;
          notifyListeners();
          throw UpdateFlowException(e.friendly);
        }
        log_('WiFi ops not found, using update page');
      } on UpdateFlowException catch (e) {
        await _leaveHotspot();
        if (updatePhase != UpdatePhase.readyToApply) {
          updatePhase = UpdatePhase.failed;
          wifiProblem ??= e.message;
          notifyListeners();
        }
        rethrow;
      }
    }
    updatePhase = UpdatePhase.transferring;
    notifyListeners();
    try {
      try {
        await service.upload(
          base: url,
          image: image,
          md5Hex: imageMd5(image),
          filename:
              '${version.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_')}.bin',
          onProgress: (sent, total) {
            wifiProgress = total == 0 ? 0 : sent / total;
            notifyListeners();
          },
          shouldCancel: () => cancelRequested,
        );
      } on WifiUploadCancelled {
        const message = 'The upload was stopped.';
        wifiProblem = message;
        updatePhase = UpdatePhase.failed;
        notifyListeners();
        throw UpdateFlowException(message);
      } on WifiOtaException catch (e) {
        wifiProblem = e.friendly;
        updatePhase = UpdatePhase.failed;
        notifyListeners();
        throw UpdateFlowException(e.friendly);
      }

      // ElegantOTA reboots the node itself. There is no verified spare slot
      // and no `ota apply`; prove the result with a version read and, on fork
      // firmware, the running image hash.
      updatePhase = UpdatePhase.verifying;
      notifyListeners();
      final matched = await flow.awaitVersion(
        t,
        adminPassword,
        version,
        expectedImageSha256: sha256List(image),
      );
      verificationLevel =
          wifiOnlyMode ? VerificationLevel.versionOnly : VerificationLevel.hash;
      verifyMatched = matched;
      rolledBack = false;
      updatePhase = matched ? UpdatePhase.done : UpdatePhase.failed;
      if (!matched) {
        wifiProblem = 'The repeater did not come back on the new firmware. '
            'Check it before trying again.';
      }
      notifyListeners();
    } finally {
      await _leaveHotspot();
    }
  }

  /// Start the repeater's BLE OTA service over the companion CLI. The reply
  /// is the same `OK - mac: ...` as the old DFU trigger; `start ota ble`
  /// selects BLE without opening the ESP32 WiFi update page.
  Future<String> _startBleOtaOnRepeater(Contact t, UpdateFlow flow) async {
    late final String reply;
    try {
      reply = await flow.client.remoteCli(t, 'start ota ble');
    } catch (_) {
      throw UpdateFlowException(
          'No answer from the repeater. Outcome unknown; try again.');
    }
    final trimmed = reply.trim();
    if (trimmed.toLowerCase().startsWith('err') || trimmed == 'Error') {
      throw UpdateFlowException(
        'The repeater could not start Bluetooth update. It may not be a BLE '
        'OTA build.',
        deviceReply: trimmed,
      );
    }
    if (!isBleOtaStartReply(trimmed)) {
      throw UpdateFlowException('The repeater did not start Bluetooth update.',
          deviceReply: trimmed);
    }
    return trimmed;
  }

  /// Release the companion BLE link for the direct phone-to-repeater GATT
  /// connection. The normal link watcher is paused so this intentional
  /// release is not reported as a lost companion or armed for passive
  /// reconnect while the direct BLE transfer runs. Returns true when a BLE
  /// companion was suspended and must be restored.
  Future<bool> _suspendCompanionForBle() async {
    if (transportKind != 'ble' || _link == null) return false;
    await _linkStateSub?.cancel();
    _linkStateSub = null;
    try {
      await _link?.disconnect();
    } catch (_) {}
    linkDown = false;
    notifyListeners();
    return true;
  }

  /// Bring the companion back after the direct BLE session closes. A failed
  /// reconnect keeps the staged image and leaves [linkDown] for the Transfer
  /// screen's Reconnect companion action; it must not turn a finished BLE
  /// transfer into a failure whose Retry would abort the verified staging.
  Future<void> _restoreCompanionAfterBle() async {
    try {
      await reconnect();
    } catch (e) {
      log_('could not reconnect the companion: $e');
      bleOtaProblem =
          'The companion did not reconnect. Reconnect it, then commit the update.';
      notifyListeners();
    }
  }

  /// Direct BLE OTA ops to an nRF52 or ESP32 repeater. `start ota ble` arms
  /// the GATT service over the companion, the phone connects to the repeater
  /// itself, and the verified op stream is planned against the running image
  /// and sent in windows. The companion is only needed to arm and later to
  /// commit/verify.
  Future<void> runBleOtaUpdate({required String version}) async {
    final t = target;
    final flow = _flow;
    final image = _selectedImage;
    if (t == null || flow == null || image == null) {
      throw StateError('update not ready');
    }
    if (!bleOtaSupported) {
      throw UpdateFlowException(
          'Bluetooth update is not available on this repeater');
    }
    cancelRequested = false;
    bleOtaProblem = null;
    bleOtaProgress = 0;
    updatePhase = UpdatePhase.staging;
    log_('starting Bluetooth update on the repeater');
    notifyListeners();

    var companionSuspended = false;
    BleOtaSession? session;
    try {
      final startReply = await _startBleOtaOnRepeater(t, flow);
      final mac = bleOtaMacFromStartReply(startReply);
      companionSuspended = await _suspendCompanionForBle();
      final connector = bleOtaConnectorFactory ?? PlatformBleOtaConnector();
      if (!await connector.supported) {
        throw const BleOtaConnectionException(
            'Bluetooth update is not available on this platform.');
      }
      log_('connecting directly to the repeater over Bluetooth');
      notifyListeners();
      session = await connector.connect(mac: mac);
      final active = session;
      await _runOpsTransfer(_OpsTransport(
        label: 'Bluetooth',
        status: () => active.status(),
        stage: ({
          required int size,
          required String shaHex,
          required String version,
        }) =>
            active.stage(size: size, shaHex: shaHex, version: version),
        postOps: (frames) => active.postOps(frames),
        query: (frame) => active.query(frame),
        abort: () => active.abort(),
        describeError: (e) => e is BleOtaOpsException
            ? e.friendly
            : 'Bluetooth update failed: $e',
        setProblem: (message) => bleOtaProblem = message,
        setProgress: (value) => bleOtaProgress = value,
        onReady: () => bleOtaProgress = 1,
      ));
    } on UpdateComparisonCancelledException {
      rethrow;
    } on BleOtaOpsException catch (e) {
      if (updatePhase != UpdatePhase.readyToApply) {
        updatePhase = UpdatePhase.failed;
      }
      bleOtaProblem = e.friendly;
      notifyListeners();
      throw UpdateFlowException(e.friendly);
    } on BleOtaConnectionException catch (e) {
      if (updatePhase != UpdatePhase.readyToApply) {
        updatePhase = UpdatePhase.failed;
      }
      bleOtaProblem = e.friendly;
      notifyListeners();
      throw UpdateFlowException(e.friendly);
    } on UpdateFlowException catch (e) {
      if (updatePhase != UpdatePhase.readyToApply) {
        updatePhase = UpdatePhase.failed;
      }
      bleOtaProblem ??= e.message;
      notifyListeners();
      rethrow;
    } catch (e) {
      if (updatePhase != UpdatePhase.readyToApply) {
        updatePhase = UpdatePhase.failed;
      }
      final message = 'Bluetooth update failed: $e';
      bleOtaProblem = message;
      notifyListeners();
      throw UpdateFlowException(message);
    } finally {
      try {
        await session?.close();
      } catch (_) {}
      if (companionSuspended) await _restoreCompanionAfterBle();
    }
  }

  /// LoRa ops over WiFi. The op frames are the LoRa wire format sent as HTTP
  /// windows to the ops server started by the same `start ota`. New firmware
  /// answers raw read-only queries so the app plans a delta and compresses
  /// the stream; older firmware keeps the full-image path.
  Future<void> _runWifiOpsTransfer(Uri elegantBase) {
    final opsBase = wifiOpsBase(elegantBase);
    final client = wifiOpsClientFactory ?? WifiOtaOpsClient();
    return _runOpsTransfer(_OpsTransport(
      label: 'WiFi',
      status: () => client.status(opsBase),
      stage: ({
        required int size,
        required String shaHex,
        required String version,
      }) =>
          client.stage(opsBase, size: size, shaHex: shaHex, version: version),
      postOps: (frames) => client.postOps(opsBase, frames),
      query: (frame) => client.query(opsBase, frame),
      abort: () => client.abort(opsBase),
      describeError: (e) =>
          e is WifiOtaOpsException ? e.friendly : 'WiFi update failed: $e',
      isMissing: (e) => e is WifiOtaOpsException && e.notFound,
      setProblem: (message) => wifiProblem = message,
      setProgress: (value) => wifiProgress = value,
      onReady: () {
        _wifiOpsActive = true;
        wifiProgress = 1;
      },
    ));
  }

  /// Query the fresh running-image handshake over a direct BLE/WiFi ops
  /// transport. Returns null when every try failed; a stop pressed while a
  /// query is in flight throws the cancellation exception instead.
  Future<OtaNodeInfo?> _queryDirectInfo(_OpsTransport transport) async {
    for (var attempt = 0; attempt < 3; attempt++) {
      if (_compareCancelled) throw const UpdateComparisonCancelledException();
      try {
        final reply = await transport.query(buildInfo());
        final info = parseInfoReport(reply);
        if (info != null) return info;
        log_('compare: OP_INFO reply was malformed');
      } catch (e) {
        if (_compareCancelled) {
          throw const UpdateComparisonCancelledException();
        }
        log_('compare: OP_INFO query failed (${transport.describeError(e)})');
      }
      if (attempt < 2) {
        await Future<void>.delayed(const Duration(milliseconds: 150));
      }
    }
    return null;
  }

  /// Best-effort fresh OP_STATUS_REPORT. Null means the query failed or the
  /// reply was malformed; the caller then keeps raw literals because the
  /// codec mask is unknown.
  Future<OtaNodeStatus?> _queryDirectStatus(_OpsTransport transport) async {
    if (_compareCancelled) throw const UpdateComparisonCancelledException();
    try {
      final reply = await transport.query(buildStatusQuery());
      final status = parseStatusReport(reply);
      if (status == null) log_('compare: OP_STATUS reply was malformed');
      return status;
    } catch (e) {
      if (_compareCancelled) {
        throw const UpdateComparisonCancelledException();
      }
      log_('compare: OP_STATUS query failed (${transport.describeError(e)})');
      return null;
    }
  }

  /// Tier 1 local base first, then the node-side block-hash comparison.
  /// Comparison failure falls back to a compressed full image, never to
  /// staging the wrong bytes.
  Future<RemoteDiffResult> _computeDirectDiff(
    _OpsTransport transport,
    OtaNodeInfo fresh,
    Uint8List image,
  ) async {
    if (fresh.supportsDelta && !fresh.runningSha256.every((b) => b == 0)) {
      final oracle = _oracle();
      Uint8List? base;
      try {
        base = await oracle.findBaseImage(
          nodeInfo: fresh,
          env: environmentForTargetId(fresh.targetId),
          log: log_,
        );
      } catch (_) {
        base = null;
      }
      if (_compareCancelled) throw const UpdateComparisonCancelledException();
      if (base != null) {
        final node = RunningImageInfo(
          size: base.length,
          segments: const [],
          sha256: fresh.runningSha256,
        );
        try {
          final result = oracle.planDiff(base: base, image: image, node: node);
          diffIsLocalPlan = true;
          diffBaseImage = base;
          return result;
        } catch (_) {
          // Fall through to the remote comparison.
        }
      }
    }
    diffIsLocalPlan = false;
    diffBaseImage = null;
    final oracle = DirectBlockHashOracle(
      queryFrame: transport.query,
      shouldCancel: () => _compareCancelled,
    );
    try {
      return await computeRemoteDiff(
        client: oracle,
        image: image,
        onProgress: (p) {
          compareProgress = p;
          notifyListeners();
        },
        shouldCancel: () => _compareCancelled,
      );
    } on RemoteDiffException catch (e) {
      if (_compareCancelled) {
        throw const UpdateComparisonCancelledException();
      }
      log_('compare failed: ${e.message}; sending a compressed full image');
    } catch (e) {
      if (_compareCancelled) {
        throw const UpdateComparisonCancelledException();
      }
      log_('compare failed: $e; sending a compressed full image');
    }
    compareProgress = null;
    return RemoteDiffResult(
      ops: [LiteralOp(image)],
      literalBytes: image.length,
      copyBytes: 0,
      node: RunningImageInfo(
          size: 0, segments: const [], sha256: fresh.runningSha256),
      queries: 0,
      rangesHashed: 0,
      shiftProbeBatches: 0,
      upToDate: false,
    );
  }

  /// Plan the update stream over a direct ops transport when the firmware
  /// advertises raw queries. Returns null when the feature is absent or the
  /// capability query failed, so the caller keeps the legacy full-image path.
  Future<_DirectOpsPlan?> _planDirectOps(
      _OpsTransport transport, Uint8List image) async {
    final info = nodeInfo;
    if (info == null || !info.supportsOpsQuery) return null;
    final imageSha = sha256List(image);
    final imageShaHex = bytesToHex(imageSha);
    clearComparison();
    _compareCancelled = false;
    comparing = true;
    updatePhase = UpdatePhase.comparing;
    notifyListeners();
    try {
      final fresh = await _queryDirectInfo(transport);
      if (_compareCancelled) throw const UpdateComparisonCancelledException();
      if (fresh == null) {
        log_(
            'compare unavailable over ${transport.label}; sending the full image');
        return null;
      }
      if (fresh.targetId != info.targetId) {
        throw UpdateFlowException(
            'node is board ${fresh.targetId.toRadixString(16).padLeft(8, '0')}…, '
            'image is for ${info.targetId.toRadixString(16).padLeft(8, '0')}…');
      }
      if (fresh.slotSize == 0) {
        throw UpdateFlowException(otaUnsupportedSlotMessage);
      }
      if (image.length > fresh.slotSize) {
        throw UpdateFlowException(
            "image is larger than this repeater's update slot");
      }
      nodeInfo = fresh;
      notifyListeners();
      if (_sameBytes(fresh.runningSha256, imageSha)) {
        final result = RemoteDiffResult(
          ops: const [],
          literalBytes: 0,
          copyBytes: 0,
          node: RunningImageInfo(
              size: image.length,
              segments: const [],
              sha256: fresh.runningSha256),
          queries: 1,
          rangesHashed: 0,
          shiftProbeBatches: 0,
          upToDate: true,
        );
        remoteDiff = result;
        return _DirectOpsPlan(upToDate: true, plan: null, diff: result);
      }
      final caps = await _queryDirectStatus(transport);
      if (_compareCancelled) throw const UpdateComparisonCancelledException();
      final runningShaHex = bytesToHex(fresh.runningSha256);
      OtaStatus? stale;
      try {
        stale = OtaStatus.parse(await transport.status());
      } catch (e) {
        if (transport.missing(e)) rethrow;
        log_('status read failed (${transport.describeError(e)})');
      }
      if (_compareCancelled) throw const UpdateComparisonCancelledException();
      final cache = _opsPlanCache;
      final cacheMatches = cache != null &&
          cache.transportKey == transport.label &&
          cache.targetId == fresh.targetId &&
          cache.imageShaHex == imageShaHex &&
          cache.runningShaHex == runningShaHex;
      final resumeStaging = stale != null &&
          stale.state == OtaPhase.staging &&
          stale.size == image.length &&
          cacheMatches;
      if (resumeStaging) {
        log_('resuming the staged image at ${stale.offset} of '
            '${stale.size} bytes');
        diffIsLocalPlan = cache.localPlan;
        diffBaseImage = cache.baseImage;
        remoteDiff = cache.diff;
        return _DirectOpsPlan(
            upToDate: false, plan: cache.plan, diff: cache.diff);
      }
      if (stale != null &&
          (stale.state == OtaPhase.staging || stale.state == OtaPhase.ready)) {
        // A different stream, image or app run owns the staged bytes. Clear
        // it so the new plan starts from a clean session.
        await transport.abort();
        if (_compareCancelled) {
          throw const UpdateComparisonCancelledException();
        }
        _opsPlanCache = null;
      } else if (stale == null && !cacheMatches) {
        // The status read did not tell us what is staged. With no matching
        // saved plan, clear the session rather than risk feeding new frames
        // into another stream's watermark.
        try {
          await transport.abort();
        } catch (_) {}
        if (_compareCancelled) {
          throw const UpdateComparisonCancelledException();
        }
        _opsPlanCache = null;
      }
      if (cacheMatches && _opsPlanCache != null) {
        log_('re-using the planned update stream');
        diffIsLocalPlan = cache.localPlan;
        diffBaseImage = cache.baseImage;
        remoteDiff = cache.diff;
        return _DirectOpsPlan(
            upToDate: false, plan: cache.plan, diff: cache.diff);
      }
      final result = await _computeDirectDiff(transport, fresh, image);
      if (result.upToDate) {
        remoteDiff = result;
        return _DirectOpsPlan(upToDate: true, plan: null, diff: result);
      }
      final plan = planOpsWire(
        diffOps: result.ops,
        caps: caps,
        info: fresh,
        localPlan: diffIsLocalPlan,
        base: diffIsLocalPlan ? diffBaseImage : null,
        maxLiteral: fresh.maxLiteral,
      );
      log_('comparison: ${result.copyBytes} bytes reused, '
          '${result.literalBytes} to send (${result.queries} queries)');
      if (plan.compressedLiteralBytes > 0) {
        log_('compressed ${plan.rawLiteralBytes} literal bytes '
            'to ${plan.compressedLiteralBytes}');
      }
      if (plan.usedStream) {
        log_('stream encoding: ${plan.streamBlocks} blocks, '
            '${plan.streamCompressedBytes} compressed bytes');
      }
      remoteDiff = result;
      _opsPlanCache = _OpsPlanCacheEntry(
        transportKey: transport.label,
        targetId: fresh.targetId,
        imageShaHex: imageShaHex,
        runningShaHex: runningShaHex,
        diff: result,
        plan: plan,
        localPlan: diffIsLocalPlan,
        baseImage: diffIsLocalPlan ? diffBaseImage : null,
      );
      return _DirectOpsPlan(upToDate: false, plan: plan, diff: result);
    } on UpdateComparisonCancelledException {
      compareProgress = null;
      updatePhase = UpdatePhase.idle;
      log_('comparison stopped: nothing was staged');
      rethrow;
    } finally {
      comparing = false;
      _compareCancelled = false;
      notifyListeners();
    }
  }

  /// Shared ops transfer for the non-LoRa transports (WiFi HTTP and direct BLE
  /// GATT). Status/stage/window/retry/poll behavior lives here so both
  /// transports keep the same firmware contract and progress rules. New
  /// firmware is diffed and compressed through the query path; older firmware
  /// keeps the full-image stream.
  Future<void> _runOpsTransfer(_OpsTransport transport) async {
    final image = _selectedImage!;
    final initialInfo = nodeInfo!;
    if (image.length > initialInfo.slotSize) {
      throw UpdateFlowException(
          "image is larger than this repeater's update slot");
    }
    final sha = sha256List(image);
    clearComparison();
    _compareCancelled = false;
    _DirectOpsPlan? direct;
    if (initialInfo.supportsOpsQuery) {
      direct = await _planDirectOps(transport, image);
      if (direct != null && direct.upToDate) {
        updatePhase = UpdatePhase.upToDate;
        log_('this node already runs exactly this image');
        notifyListeners();
        return;
      }
    }
    final wireOps = direct?.plan?.wireOps ?? wireOpsFor([LiteralOp(image)]);
    final info = nodeInfo!;
    updatePhase = UpdatePhase.staging;
    log_('arming the update over ${transport.label}');
    notifyListeners();
    if (direct == null) {
      // Legacy path for firmware without the query feature (or a failed
      // capability query): keep the original full-image stale check and
      // same-size resume rule.
      try {
        final stale = OtaStatus.parse(await transport.status());
        final sameSizeResume = stale != null &&
            stale.state == OtaPhase.staging &&
            stale.size == image.length &&
            _opsPlanCache == null;
        if (sameSizeResume) {
          log_('resuming the staged image at ${stale.offset} of '
              '${stale.size} bytes');
        } else if (stale != null &&
            (stale.state == OtaPhase.staging ||
                stale.state == OtaPhase.ready)) {
          await transport.abort();
          _opsPlanCache = null;
        }
      } catch (e) {
        if (transport.missing(e)) rethrow;
      }
    }
    final shaHex = sha256.convert(image).toString();
    final stageReply = await transport.stage(
      size: image.length,
      shaHex: shaHex,
      version: selectedVersion ?? 'unknown',
    );
    final token = parseStageToken(stageReply);
    if (token == null) {
      throw UpdateFlowException('staging was refused',
          deviceReply: describeOtaError(OtaCliCommand.stage, stageReply));
    }
    final start = buildStart(
      size: image.length,
      sha256: sha,
      targetId: info.targetId,
      token: token,
    );
    final allFrames = <Uint8List>[start, ...wireOps.frames];
    final prefix = List<int>.filled(allFrames.length + 1, 0);
    for (var i = 0; i < allFrames.length; i++) {
      prefix[i + 1] = prefix[i] + allFrames[i].length;
    }
    final totalBytes = prefix.last;
    opsTransferTotalBytes = totalBytes;
    double progressAt(int cursor) =>
        totalBytes == 0 ? 0 : prefix[cursor] / totalBytes;
    updatePhase = UpdatePhase.transferring;
    notifyListeners();
    var cursor = 0;
    while (cursor < allFrames.length) {
      if (cancelRequested) {
        await _stopOpsTransfer(transport);
      }
      final window = opsWindow(allFrames, cursor);
      final end = cursor + window.length;
      late OtaOpsReply result;
      var attempt = 0;
      while (true) {
        attempt++;
        try {
          result = await transport.postOps(window);
          break;
        } catch (e) {
          if (transport.missing(e) && cursor == 0) rethrow;
          final friendly = transport.describeError(e);
          if (attempt >= 3) {
            transport.setProblem(friendly);
            updatePhase = UpdatePhase.failed;
            notifyListeners();
            throw UpdateFlowException(
                '$friendly. The staged image was kept; retry to resume.');
          }
          // A lost reply is not proof of loss: resending a window the node
          // already applied is dropped in order, and the ask below repairs
          // the cursor. Three failed contacts mean the link is down.
          log_('window at $cursor failed ($friendly); resending');
          await _waitUnlessCancelled(const Duration(seconds: 1));
          if (cancelRequested) await _stopOpsTransfer(transport);
        }
      }
      final status = OtaStatus.parse(result.status);
      if (status != null && status.state == OtaPhase.error) {
        throw UpdateFlowException(
          'the staged image did not pass verification (${otaErrLabel(status.err)})',
        );
      }
      final next = result.nextExpected;
      if (next != null) {
        // Index in allFrames is seq, START is seq 0 at index 0.
        cursor = next.clamp(0, allFrames.length);
      } else {
        cursor = end;
      }
      transport.setProgress(progressAt(cursor));
      notifyListeners();
      if (status != null && status.state == OtaPhase.ready) {
        cursor = allFrames.length;
        transport.setProgress(1);
      }
    }
    // The node verifies the SHA at OP_END in flash. Poll over the same
    // transport until ready; a single hiccup must not fail a verified
    // staging, so retry until the deadline and honor Pause.
    final deadline = DateTime.now().add(const Duration(seconds: 60));
    for (;;) {
      if (cancelRequested) {
        await _stopOpsTransfer(transport);
      }
      String text;
      try {
        text = await transport.status();
      } catch (e) {
        if (transport.missing(e) || DateTime.now().isAfter(deadline)) {
          throw UpdateFlowException(transport.describeError(e));
        }
        await _waitUnlessCancelled(const Duration(milliseconds: 500));
        continue;
      }
      final status = OtaStatus.parse(text);
      if (status == null) {
        if (DateTime.now().isAfter(deadline)) {
          throw UpdateFlowException('unparseable ${transport.label} status',
              deviceReply: text);
        }
        await _waitUnlessCancelled(const Duration(milliseconds: 500));
        continue;
      }
      if (status.state == OtaPhase.ready) break;
      if (status.state == OtaPhase.error) {
        throw UpdateFlowException(
          'the staged image did not pass verification (${otaErrLabel(status.err)})',
        );
      }
      if (DateTime.now().isAfter(deadline)) {
        throw UpdateFlowException('the node did not finish verifying in time');
      }
      await _waitUnlessCancelled(const Duration(milliseconds: 500));
    }
    transport.onReady();
    updatePhase = UpdatePhase.readyToApply;
    log_('the repeater verified the image over ${transport.label}');
    notifyListeners();
  }

  Future<void> _stopOpsTransfer(_OpsTransport transport) async {
    try {
      await transport.abort();
    } catch (_) {}
    const message = 'The upload was stopped.';
    transport.setProblem(message);
    updatePhase = UpdatePhase.failed;
    notifyListeners();
    throw UpdateFlowException(message);
  }

  /// Save the recovery record for an observer download. The repeater holds
  /// the image, so the plan carries no frames, only the version, SHA-256
  /// and size needed to offer the apply after a reconnect.
  Future<void> _saveOnlineFetchPlan(
    Contact t, {
    required String version,
    required String sha,
    int? size,
  }) =>
      saveResumePlan(
        t: t,
        image: _selectedImage,
        targetId: nodeInfo?.targetId ?? 0,
        frames: const <Uint8List>[],
        version: version,
        sha256: sha,
        imageSize: size,
        onlineFetch: true,
        sessionId: 0,
      );

  /// Observer-only download: the repeater fetches the release itself, verifies
  /// it into its spare slot, and waits for the same commit step as LoRa.
  Future<void> runOnlineFetch({required String version}) async {
    final t = target;
    final flow = _flow;
    if (t == null || flow == null) throw StateError('update not ready');
    if (!onlineFetchReady) {
      throw UpdateFlowException(
          'Choose a release with a known SHA-256 for this repeater first');
    }
    final token = selectedVersionToken!;
    final sha = selectedSha256!;
    final size = selectedImageSize;
    cancelRequested = false;
    onlineNetStatus = null;
    updatePhase = UpdatePhase.staging;
    log_('arming the download of $token on the repeater');
    notifyListeners();

    final deadline = DateTime.now().add(const Duration(minutes: 10));
    try {
      // A verified image from an earlier attempt that was never applied is
      // kept, not discarded as stale, when it is the size this run
      // selected: offer the commit instead of downloading it all again.
      final existing = await flow.status(t);
      // A saved plan for this repeater with a different SHA-256 describes
      // a different staged image, even at the same size: never preserve
      // it as this run's image.
      final savedPlan = resumePlan;
      final planContradictsSelection = savedPlan != null &&
          savedPlan.targetPublicKeyHex.toLowerCase() ==
              t.publicKeyHex.toLowerCase() &&
          savedPlan.imageSha256.toLowerCase() != sha.toLowerCase();
      if (existing?.state == OtaPhase.ready &&
          size != null &&
          size > 0 &&
          existing!.size == size &&
          !planContradictsSelection) {
        await _saveOnlineFetchPlan(t, version: version, sha: sha, size: size);
        updatePhase = UpdatePhase.readyToApply;
        log_('the repeater already holds a verified staged image '
            'ready to apply');
        notifyListeners();
        return;
      }
      if (existing != null &&
          (existing.state == OtaPhase.staging ||
              existing.state == OtaPhase.ready)) {
        log_(existing.state == OtaPhase.ready
            ? 'discarding a verified staging that was never applied'
            : 'clearing a stranded partial staging '
                '(off=${existing.offset} of ${existing.size} bytes)');
        await flow.abortQuietly(t);
      }
      // Save the recovery record before arming the download, so losing the
      // connection (or the app) cannot strand a verified image on the
      // repeater with nothing here to offer the apply.
      await _saveOnlineFetchPlan(t, version: version, sha: sha, size: size);
      await flow.startOnlineFetch(t, token, sha);
      updatePhase = UpdatePhase.transferring;
      notifyListeners();

      // Poll `ota net` every few seconds: the download runs over the
      // repeater's WiFi, and LoRa exchanges with it are pure overhead
      // (every poll is an encrypted round trip across the mesh, and a busy
      // node answers them slowly while it is writing flash). One command
      // per cycle also removes a whole class of reply cross-talk: a
      // timed-out poll's late reply can no longer be consumed as the answer
      // to a different command. `net=ready` implies the staged image passed
      // verification; `awaitReady` below confirms it with `ota status`.
      // If `ota net` yields nothing twice in a row (lost replies or an
      // older CLI), alternate in an `ota status` cycle so readiness/errors
      // are still noticed; still one command per cycle.
      var nullNetPolls = 0;
      var statusPollNext = false;
      while (DateTime.now().isBefore(deadline) && !cancelRequested) {
        if (statusPollNext) {
          statusPollNext = false;
          final status = await flow.status(t);
          if (cancelRequested) break;
          if (status?.state == OtaPhase.error) {
            throw UpdateFlowException(
                'the download failed: ${otaErrLabel(status!.err)}');
          }
          if (status?.state == OtaPhase.ready) break;
        } else {
          final net = await flow.netStatus(t);
          if (cancelRequested) break;
          if (net != null) {
            nullNetPolls = 0;
            onlineNetStatus = net;
            notifyListeners();
            if (net.phase == WifiNetPhase.error) {
              final status = await flow.status(t);
              final detail =
                  status == null ? 'error ${net.err}' : otaErrLabel(status.err);
              throw UpdateFlowException('the download failed: $detail');
            }
            if (net.phase == WifiNetPhase.ready) break;
          } else if (++nullNetPolls >= 2) {
            nullNetPolls = 0;
            statusPollNext = true;
          }
        }
        await _waitUnlessCancelled(onlineFetchPollInterval);
      }
      if (cancelRequested) {
        await flow.abortQuietly(t);
        await _discardResumeRecord();
        throw UpdateFlowException('the download was stopped');
      }
      await flow.awaitReady(t);
      updatePhase = UpdatePhase.readyToApply;
      log_('the repeater downloaded and verified the image');
      notifyListeners();
    } catch (e) {
      // A lost connection is not a cancelled download: the repeater may
      // still be fetching, and the saved plan lets a reconnect check again.
      // Only the cancel branch above aborts the node's download.
      updatePhase = UpdatePhase.failed;
      notifyListeners();
      if (e is UpdateFlowException) rethrow;
      throw UpdateFlowException('the download failed: $e');
    }
  }

  /// BLE DFU to an nRF52 repeater. The DFU entry is CLI first (`start ota`
  /// opens the bootloader), button fallback (hold BOOT, tap reset). The
  /// companion BLE link decided seeded versus plain in the probe, then is
  /// released before DFU scanning so the two BLE connections never collide.
  Future<void> runDfuUpdate({required String version}) async {
    final t = target;
    final flow = _flow;
    final image = _selectedImage;
    if (t == null || flow == null || image == null) {
      throw StateError('update not ready');
    }
    if (!dfuSupported) {
      throw UpdateFlowException(
          'Bluetooth DFU is not available on this repeater');
    }
    final connector = dfuConnectorFactory ??
        (Platform.isAndroid
            ? AndroidDfuConnector()
            : const ManualDfuConnector());
    cancelRequested = false;
    dfuProblem = null;
    dfuProgress = 0;
    dfuPreflight = false;
    dfuNeedsButton = false;
    updatePhase = UpdatePhase.staging;
    log_('opening DFU mode over Bluetooth');
    notifyListeners();

    if (!await connector.supported) {
      dfuPreflight = true;
      dfuProblem = dfuManualFallback;
      updatePhase = UpdatePhase.failed;
      notifyListeners();
      throw UpdateFlowException(dfuManualFallback);
    }

    // Seeded versus plain, decided by the probe: DFU on a seeded node
    // installs the OTA build so LoRa OTA survives. Never silently downgrade.
    final selected = selectedEnvironment;
    final seeded = dfuSeeded;
    if (selected != null) {
      if (seeded && !isSeededEnvironment(selected)) {
        const message = 'This repeater is seeded for LoRa OTA. Plain DFU would '
            'downgrade it out of LoRa OTA, so the update stopped.';
        dfuProblem = message;
        updatePhase = UpdatePhase.failed;
        notifyListeners();
        throw UpdateFlowException(message);
      }
      if (!seeded && isSeededEnvironment(selected)) {
        const message =
            'This repeater is not seeded. The OTA image needs the one-time '
            'Stage0 seed over USB first.';
        dfuProblem = message;
        updatePhase = UpdatePhase.failed;
        notifyListeners();
        throw UpdateFlowException(message);
      }
      final detected = detectedBoard ?? selected;
      try {
        final want = dfuEnvironmentFor(
          detectedEnv: detected,
          seeded: seeded,
          availableEnvs: knownEnvironments,
        );
        if (want != selected) {
          throw UpdateFlowException(
              'this update needs the $want image but $selected is '
              'selected. Choose that image on the firmware step first.');
        }
      } on StateError catch (e) {
        dfuProblem = '$e';
        updatePhase = UpdatePhase.failed;
        notifyListeners();
        throw UpdateFlowException('$e');
      }
    }

    final entered = await connector.enterMode(
      cli: (command) => flow.client.remoteCli(t, command),
    );
    if (entered == DfuEnterResult.needsButton) {
      dfuNeedsButton = true;
      dfuProblem = 'Hold BOOT, tap reset, then retry. The app scans for '
          'DfuTarg and transfers the image.';
      updatePhase = UpdatePhase.failed;
      notifyListeners();
      throw UpdateFlowException('the repeater did not answer the DFU request');
    }
    if (entered == DfuEnterResult.failed) {
      dfuProblem = 'DFU mode could not be entered.';
      updatePhase = UpdatePhase.failed;
      notifyListeners();
      throw UpdateFlowException('DFU mode could not be entered');
    }
    // The bootloader's DFU name appears shortly after the OK reply; scanning
    // for it here must not fight the companion BLE connection.
    if (transportKind == 'ble') {
      try {
        await _link?.disconnect();
      } catch (_) {}
    }
    String? seen;
    try {
      final device = await connector
          .scanDfuTargets()
          .first
          .timeout(const Duration(seconds: 30));
      seen = device.remoteId.str;
    } catch (_) {
      seen = null;
    }
    if (seen == null) {
      dfuProblem = 'DfuTarg was not found. Hold BOOT, tap reset, and retry.';
      updatePhase = UpdatePhase.failed;
      notifyListeners();
      throw UpdateFlowException(
          'DfuTarg was not found after entering DFU mode');
    }

    final initPacket = DfuInitPacket.forApplication(appBytes: image).encode();
    updatePhase = UpdatePhase.transferring;
    notifyListeners();
    try {
      await connector.transfer(
        initPacket: initPacket,
        image: image,
        onProgress: (progress) {
          dfuProgress = progress;
          notifyListeners();
        },
      );
    } catch (e) {
      dfuProblem = 'the DFU transfer failed: $e';
      updatePhase = UpdatePhase.failed;
      notifyListeners();
      if (e is UpdateFlowException) rethrow;
      throw UpdateFlowException(dfuProblem!);
    }
    dfuProgress = 1;
    // The bootloader reboots into the new image on execute. Reconnect so the
    // version read proves the result over the companion link.
    updatePhase = UpdatePhase.verifying;
    notifyListeners();
    if (transportKind == 'ble') {
      try {
        await reconnect();
      } catch (_) {}
    }
    final liveFlow = _flow;
    if (liveFlow == null) {
      dfuProblem = 'The repeater did not answer after DFU.';
      updatePhase = UpdatePhase.failed;
      notifyListeners();
      throw UpdateFlowException(dfuProblem!);
    }
    final matched = await liveFlow.awaitVersion(
      t,
      adminPassword,
      version,
      expectedImageSha256: sha256List(image),
    );
    verificationLevel =
        seeded ? VerificationLevel.hash : VerificationLevel.versionOnly;
    verifyMatched = matched;
    rolledBack = false;
    updatePhase = matched ? UpdatePhase.done : UpdatePhase.failed;
    if (!matched) {
      dfuProblem = 'The repeater did not come back on the new firmware. '
          'Check it before trying again.';
    }
    notifyListeners();
  }

  /// Full pipeline: move the radio if asked, stage → transfer → report ready,
  /// then put the radio back. Throws on any failure and leaves [updatePhase]
  /// at `failed` (or `idle` after a cancel) so the screen can show the way
  /// back; the transfer screen maps the exception to UI.
  Future<void> runUpdate({required String version, ResumeRun? resume}) async {
    if (_updateRunning) {
      throw StateError('an update is already running');
    }
    _updateRunning = true;
    // Name this build at the top of every run, beside the channel facts
    // logged below, so a pasted log identifies the app version (#53).
    log_(BuildInfo.logLabel);
    notifyListeners();
    try {
      await _runUpdate(version: version, resume: resume);
    } finally {
      _updateRunning = false;
      notifyListeners();
    }
  }

  Future<void> _runUpdate({required String version, ResumeRun? resume}) async {
    final t = target;
    final flow = _flow;
    if (t == null || flow == null) {
      throw StateError('update not ready');
    }
    // WiFi and Bluetooth paths do not touch the radio; they run their own
    // direct transport (with their own comparison and op stream planning).
    if (otaMethod == OtaMethod.wifi) return runWifiUpload(version: version);
    if (otaMethod == OtaMethod.ble) return runBleOtaUpdate(version: version);
    if (otaMethod == OtaMethod.onlineFetch) {
      return runOnlineFetch(version: version);
    }
    if (otaMethod == OtaMethod.dfu) return runDfuUpdate(version: version);
    final image = _selectedImage;
    if (image == null) throw StateError('update not ready');
    final planProblem = radioPlanProblem;
    if (planProblem != null) {
      throw UpdateFlowException('radio settings: $planProblem');
    }
    // The node's own target id is the authority when the handshake answered;
    // a custom build has no catalog environment to derive one from. A resumed
    // session carries the id it was armed with.
    final env = selectedEnvironment;
    final expected = (env != null && env != customEnvironment)
        ? targetIdForEnvironment(env)
        : nodeInfo?.targetId;
    final targetId = resume?.plan.targetId ?? nodeInfo?.targetId ?? expected;
    if (targetId == null) {
      throw UpdateFlowException('choose the firmware board before starting');
    }
    // Resolve the route before arming so a bad manual path leaves no armed
    // staging session behind. Off-mesh modes are zero-hop by definition.
    final route = radioPlan.requiresZeroHop
        ? OtaRoute.zeroHop(manual: true)
        : _routeFor(t);
    // A manual path override has to reach the companion before the
    // comparison/ping/staging reads, not only at transfer time: otherwise a
    // dead saved route fails the comparison before the override is applied.
    // Off-mesh plans push zero-hop in _applyRadioPlan after the node moves.
    if (!radioPlan.requiresZeroHop && route.manual) {
      final link = _link;
      if (link == null) throw StateError('no link for the update');
      try {
        await link.setContactPath(t,
            path: route.path, encodedPathLen: route.encodedPathLen);
      } catch (e) {
        throw UpdateFlowException(
            'could not set the manual path on the companion: $e');
      }
      t
        ..outPathLen = route.encodedPathLen
        ..outPath = Uint8List.fromList(route.path);
      final entered = manualRoutePath.trim();
      log_('companion route set to ${entered.isEmpty ? 'zero-hop' : entered}');
    }
    updatePhase =
        resume == null ? UpdatePhase.comparing : UpdatePhase.transferring;
    log_(resume == null
        ? 'preparing the update on the selected channel, version $version'
        : 'resuming update at op ${resume.nextExpected}/${resume.plan.frames.length}');
    notifyListeners();

    RemoteDiffResult? diff;
    _radioMoved = false;
    _compareCancelled = false;
    cancelRequested = false;
    tempRadioRenewal.clear();
    try {
      if (radioPlan.requiresZeroHop) {
        await _applyRadioPlan(t);
        if (radioPlan.mode == RadioMode.tempRadio) {
          tempRadioRenewal.arm();
        }
      }
      // Compare *after* arming: the many hash queries then travel on the
      // channel the operator chose, not on the live mesh. A stop or a failed
      // comparison is unwound by this method's finally block.
      if (resume == null) {
        diff = await _compareWhileArmed(t, image);
        if (diff.upToDate) {
          updatePhase = UpdatePhase.upToDate;
          log_('this node already runs exactly this image');
          notifyListeners();
          return;
        }
        updatePhase = UpdatePhase.staging;
        notifyListeners();
      }
      // Prove the REQ/RESPONSE route is live on the chosen path before arming:
      // a dead path would otherwise leave an armed session nobody can feed.
      if (resume == null && nodeInfo?.supportsPing == true) {
        final started = DateTime.now();
        final echo = await flow.ping(t, timing: await _timingFor(t));
        // Advisory only: the arm below is itself a round trip, so a lost
        // ping must never block an update that would otherwise work.
        log_(echo == null
            ? 'link check had no answer: continuing'
            : 'link check ok '
                '(${DateTime.now().difference(started).inMilliseconds} ms)');
      }
      // Capabilities are available before arming; the session id is not —
      // it is minted by OP_START, which the transfer sends later.
      OtaNodeStatus? caps;
      if (resume == null && nodeInfo?.supportsStatus == true) {
        caps = await flow.nodeStatus(t, timing: await _timingFor(t));
      }
      var token = 0;
      if (resume == null) {
        final stage = await flow.stage(t, image,
            version: version, expectedTargetId: expected);
        token = stage.token;
        log_(
            'armed: size=${stage.size} token=${stage.token.toRadixString(16).padLeft(8, '0')}');
      }

      // The op stream comes from the comparison against this node's
      // running image. Nothing from a local library can be stale here. A
      // resume replays the exact frames saved at arm time instead.
      // Feature gates (stream here, selective acks below) read the status
      // fetched fresh in this run when it carries features, so a node
      // reflashed since the sign-in probe cannot be sent ops it no longer
      // accepts; the probe-time OP_INFO is the fallback.
      final planned = resume == null
          ? planOpsWire(
              diffOps: diff!.ops,
              caps: caps,
              info: nodeInfo,
              localPlan: diffIsLocalPlan,
              base: diffIsLocalPlan ? diffBaseImage : null,
              maxLiteral: nodeInfo?.maxLiteral,
            )
          : null;
      final ops = planned?.ops ?? const <DeltaOp>[];
      final wireOps =
          resume != null ? WireOps(resume.plan.frames) : planned!.wireOps;
      if (resume == null) {
        log_('comparison: ${diff!.copyBytes} bytes reused, '
            '${diff.literalBytes} to send (${diff.queries} queries)');
        if (planned!.compressedLiteralBytes > 0) {
          log_('compressed ${planned.rawLiteralBytes} literal bytes '
              'to ${planned.compressedLiteralBytes}');
        }
        if (planned.usedStream) {
          log_('stream encoding: ${planned.streamBlocks} blocks, '
              '${planned.streamCompressedBytes} compressed bytes');
        }
        // The node keeps staged bytes only while it stays powered. Save the
        // frames now so a dead app can resume without rebuilding the diff.
        await saveResumePlan(
            t: t,
            image: image,
            targetId: targetId,
            frames: wireOps.frames,
            version: version,
            sessionId: 0, // no OP_START yet: no session id to record
            cumulativeRetries: 0,
            cumulativeDuplicateOps: 0,
            cumulativeFailedAsks: 0);
      }

      final sha = sha256List(image);
      progress = null;
      notifyListeners();

      TransferResult? transferResult;
      try {
        await _ensureNodeDutyCycle(t);
        final transferTiming = await _timingFor(t);
        final channelLine = channelLogLine(transferTiming);
        if (channelLine != null) log_(channelLine);
        // A fresh update is still in staging here. Without this the Transfer
        // step never shows as active (a resume already starts in
        // transferring, which is why pause/resume appeared to fix it).
        updatePhase = UpdatePhase.transferring;
        notifyListeners();
        // Selective acks are on only if the node says it has them, and over a
        // lossy relay the sign-in probe is often lost. A lost answer is not a
        // node without the feature: ask again rather than fall back silently.
        if (nodeInfo == null) await retryNodeInfo();
        final (selectiveAck, why) =
            selectiveAckForFeatures(transferGateFeatures(caps, nodeInfo));
        log_(why);
        transferResult = await flow.transfer(
          target: t,
          contract: OtaStartContract(
            imageSize: image.length,
            imageSha256: sha,
            targetId: targetId,
            token: token,
          ),
          ops: ops,
          wireOps: wireOps,
          resumeFrom: resume?.nextExpected ?? 1,
          cumulativeRetries: resume?.plan.cumulativeRetries ?? 0,
          cumulativeDuplicateOps: resume?.plan.cumulativeDuplicateOps ?? 0,
          cumulativeFailedAsks: resume?.plan.cumulativeFailedAsks ?? 0,
          route: route,
          timing: transferTiming,
          nodeDutyCycle: nodeDutyCycle,
          selectiveAck: selectiveAck,
          onProgress: (p) {
            progress = p;
            notifyListeners();
          },
          onLog: log_,
          onWindowBoundary: () => _renewTempRadioIfNeeded(t),
          shouldCancel: () => cancelRequested || tempRadioRenewal.abandoned,
        );
      } on OtaTransferException catch (e) {
        if (e is OtaContactLostException) {
          // Lost contact (asks unanswered, a window never acknowledged, or
          // the companion link dropped). Pause exactly like an operator
          // cancel: the node keeps its staged bytes, the plan below is
          // persisted here, before the finally block restores the radios,
          // and nothing is aborted on either a fresh or a resumed attempt.
          log_('lost contact with the repeater: pausing the transfer');
          await pauseTransfer(
            t: t,
            image: image,
            targetId: targetId,
            frames: wireOps.frames,
            version: version,
            nextExpected: (progress?.opsApplied ?? 0) + 1,
            cumulativeRetries: progress?.retries,
            cumulativeDuplicateOps: progress?.duplicateOps,
            cumulativeFailedAsks: progress?.failedAsks,
          );
          throw const UpdatePausedException();
        }
        if (tempRadioRenewal.abandoned) {
          // The temporary window could not be renewed. Pause rather than
          // abort: the node keeps its staged bytes and resuming arms a fresh
          // chunk from the current watermark.
          log_('temporary channel renewal failed: pausing the transfer');
          await pauseTransfer(
            t: t,
            image: image,
            targetId: targetId,
            frames: wireOps.frames,
            version: version,
            nextExpected: (progress?.opsApplied ?? 0) + 1,
            cumulativeRetries: progress?.retries,
            cumulativeDuplicateOps: progress?.duplicateOps,
            cumulativeFailedAsks: progress?.failedAsks,
          );
          throw const UpdatePausedException();
        }
        if (cancelRequested) {
          // Pausing keeps both halves of the upload: the node's staged bytes
          // and the app's saved op stream. Nothing is aborted or discarded.
          await pauseTransfer(
            t: t,
            image: image,
            targetId: targetId,
            frames: wireOps.frames,
            version: version,
            nextExpected: (progress?.opsApplied ?? 0) + 1,
            cumulativeRetries: progress?.retries,
            cumulativeDuplicateOps: progress?.duplicateOps,
            cumulativeFailedAsks: progress?.failedAsks,
          );
          throw const UpdatePausedException();
        }
        // A genuine transfer failure still ends the staged session on a fresh
        // attempt. A resume keeps it: the node has everything below
        // next_expected, so the operator can reconnect and try again.
        if (resume == null) await flow.abortQuietly(t);
        throw UpdateFlowException('transfer failed: ${e.message}');
      }
      // A transport-layer failure (e.g. the companion's binary-request
      // timeout) throws something that is not an OtaTransferException.
      // Lost contact pauses like the typed outcome above; a definite
      // node/protocol error still ends the staged session on a fresh
      // attempt and leaves the UI in the failed state, never stuck with a
      // dead cancel button.
      catch (e) {
        if (isContactLostError(e)) {
          log_('lost contact with the companion: pausing the transfer');
          await pauseTransfer(
            t: t,
            image: image,
            targetId: targetId,
            frames: wireOps.frames,
            version: version,
            nextExpected: (progress?.opsApplied ?? 0) + 1,
            cumulativeRetries: progress?.retries,
            cumulativeDuplicateOps: progress?.duplicateOps,
            cumulativeFailedAsks: progress?.failedAsks,
          );
          throw const UpdatePausedException();
        }
        if (resume == null) await flow.abortQuietly(t);
        throw UpdateFlowException('transfer failed: $e');
      }

      // OP_START has run by now, so the node has a session id. Record it on
      // the saved plan: on reconnect an id mismatch proves the repeater
      // restarted and its staged bytes are gone.
      if (resume == null && nodeInfo?.supportsStatus == true) {
        final live = await flow.nodeStatus(t);
        if (live != null && live.sessionId != 0) {
          await saveResumePlan(
              t: t,
              image: image,
              targetId: targetId,
              frames: wireOps.frames,
              version: version,
              nextExpected: (progress?.opsApplied ?? 0) + 1,
              sessionId: live.sessionId,
              cumulativeRetries: transferResult.retries,
              cumulativeDuplicateOps: transferResult.duplicateOps,
              cumulativeFailedAsks: transferResult.failedAsks);
        }
      }

      // Confirm the staged image passed the node's SHA gate.
      await flow.awaitReady(t);
      updatePhase = UpdatePhase.readyToApply;
      log_('staged and verified: ready to apply');
      // Reaching here means the transfer returned (every failure path
      // rethrows above), so transferResult is set.
      log_('transfer done: '
          '${transferResult.elapsed.toString().split('.').first}, '
          '${transferResult.packetsSent} packets, '
          '${transferResult.duplicateOps} re-sends, '
          '${transferResult.failedAsks} failed asks');
      notifyListeners();
    } on UpdateComparisonCancelledException catch (_) {
      // Nothing was staged, so there is no resumable upload to keep. Put the
      // radios back before publishing idle so the stopped screen cannot offer
      // "Compare again" while cleanup is still running.
      if (_radioMoved) await _restoreRadioPlan(t);
      updatePhase = UpdatePhase.idle;
      log_('comparison stopped: nothing was staged');
      notifyListeners();
      rethrow;
    } catch (e, st) {
      // Restore the radios before publishing failed: the Transfer screen's
      // retry/reconnect actions must not become tappable while this run is
      // still unwinding cleanup (that raced a second runUpdate and killed
      // its foreground service). A pause already set idle and persisted its
      // resume plan before throwing, so it keeps its idle state.
      if (_radioMoved) {
        await _restoreRadioPlan(t);
      } else {
        _restorePreset = null;
      }
      if (updatePhase != UpdatePhase.failed &&
          updatePhase != UpdatePhase.idle) {
        updatePhase = UpdatePhase.failed;
        // Arm/compare/stage/transfer failures otherwise reach only the
        // screen's error line, never the copied log an operator pastes for
        // triage.
        log_('update failed: $e');
        notifyListeners();
      }
      Error.throwWithStackTrace(e, st);
    } finally {
      // A cancellation still gets its restore here; success and the catch
      // above have already restored and cleared _radioMoved.
      if (_radioMoved) await _restoreRadioPlan(t);
    }
  }

  Future<void> saveResumePlan({
    required Contact t,
    Uint8List? image,
    required int targetId,
    required List<Uint8List> frames,
    required String version,
    int nextExpected = 1,
    int? sessionId,
    bool onlineFetch = false,
    String? sha256,
    int? imageSize,
    int? cumulativeRetries,
    int? cumulativeDuplicateOps,
    int? cumulativeFailedAsks,
  }) async {
    final store = resumeStore;
    if (store == null) return;
    try {
      final plan = ResumePlan(
        createdAt: DateTime.now().millisecondsSinceEpoch,
        targetPublicKeyHex: t.publicKeyHex,
        targetName: t.name,
        imageSha256: sha256 ??
            (image != null
                ? bytesToHex(sha256List(image))
                : selectedSha256 ?? ''),
        imageSize: imageSize ?? image?.length ?? selectedImageSize ?? 0,
        version: version,
        targetId: targetId,
        runningSha256:
            nodeInfo == null ? '' : bytesToHex(nodeInfo!.runningSha256),
        frames: List<Uint8List>.from(frames),
        radioMode: radioPlan.mode.index,
        radioPreset: radioPlan.preset,
        // Legacy field kept for format compatibility; renewal is automatic.
        radioDurationMinutes: RadioPlan.tempRadioChunkMinutes,
        enabledRadio2ForUpdate: _enabledRadio2ForUpdate,
        manualRoutePath: manualRoutePath,
        transportKind: transportKind,
        tcpHost: tcpHost,
        tcpPort: tcpPort,
        bleDeviceId: _bleDeviceId,
        nextExpected: nextExpected,
        // A pause or the post-transfer save keeps the id already on the plan;
        // the first save of a fresh update has no OP_START yet, so no id.
        sessionId: sessionId ?? resumePlan?.sessionId ?? 0,
        onlineFetch: onlineFetch,
        cumulativeRetries:
            cumulativeRetries ?? resumePlan?.cumulativeRetries ?? 0,
        cumulativeDuplicateOps:
            cumulativeDuplicateOps ?? resumePlan?.cumulativeDuplicateOps ?? 0,
        cumulativeFailedAsks:
            cumulativeFailedAsks ?? resumePlan?.cumulativeFailedAsks ?? 0,
        // The live preset the arm captured (still set at pause time), so a
        // later resume check can put the companion back on the mesh.
        livePreset: _restorePreset ?? nodePreset ?? resumePlan?.livePreset,
        // Last arm/renewal of the current temporary window, for the resume
        // screen's "switches back" time. Renewals update the in-memory
        // timer; the next save (pause, completion) persists it.
        tempArmedAt: radioPlan.mode == RadioMode.tempRadio
            ? (tempRadioRenewal.armedAt?.millisecondsSinceEpoch ??
                resumePlan?.tempArmedAt)
            : resumePlan?.tempArmedAt,
        nodeDutyCycle: nodeDutyCycle ?? resumePlan?.nodeDutyCycle,
      );
      await store.save(plan);
      resumePlan = plan;
      notifyListeners();
    } catch (e) {
      // A failed save must never hold up the update itself.
      log_('could not save the resume record: $e');
    }
  }

  /// Stop sending without throwing away the work already done. The repeater
  /// keeps its staged bytes and the app keeps the plan, so the operator can
  /// pick the update up later from the Connect screen.
  Future<void> pauseTransfer({
    required Contact t,
    required Uint8List image,
    required int targetId,
    required List<Uint8List> frames,
    required String version,
    required int nextExpected,
    int? cumulativeRetries,
    int? cumulativeDuplicateOps,
    int? cumulativeFailedAsks,
  }) async {
    await saveResumePlan(
      t: t,
      image: image,
      targetId: targetId,
      frames: frames,
      version: version,
      nextExpected: nextExpected,
      cumulativeRetries: cumulativeRetries,
      cumulativeDuplicateOps: cumulativeDuplicateOps,
      cumulativeFailedAsks: cumulativeFailedAsks,
    );
    updatePhase = UpdatePhase.idle;
    log_('paused: staged image kept; continue from the Connect screen');
    if (radioPlan.mode == RadioMode.tempRadio) {
      // The restore that follows may still fail to reach the repeater
      // (the companion link is often why we paused). Say the repeater can
      // be on the temporary channel, and when it switches back alone, so
      // a resume that cannot reach it yet does not look like a dead node.
      final armed = resumePlan?.tempArmedAt;
      log_(armed == null
          ? 'the repeater may still be on the temporary channel; it '
              'switches back by itself within 15 minutes'
          : 'the repeater may still be on the temporary channel until '
              'about ${RadioPlan.clockOf(RadioPlan.tempRevertsAt(armed))}; '
              'a resume check also tries that channel');
    }
    notifyListeners();
  }

  void _setRecoveredSelection(ResumePlan plan) {
    _recoveredSha256 = plan.imageSha256.toLowerCase();
    _recoveredImageSize = plan.imageSize > 0 ? plan.imageSize : null;
    _recoveredVersion = plan.version.isEmpty ? null : plan.version;
    _recoveredTargetId = plan.targetId;
  }

  void _clearRecoveredSelection() {
    _recoveredSha256 = null;
    _recoveredImageSize = null;
    _recoveredVersion = null;
    _recoveredTargetId = null;
  }

  Future<void> _discardResumeRecord() async {
    await resumeStore?.clear();
    _clearRecoveredSelection();
    resumePlan = null;
    resumeCheck = ResumeCheck.idle;
    resumeProblem = null;
    resumeNextExpected = null;
    resumeStatus = null;
    notifyListeners();
  }

  Contact? _contactFor(String publicKeyHex) {
    for (final c in contacts) {
      if (c.publicKeyHex.toLowerCase() == publicKeyHex.toLowerCase()) {
        return c;
      }
    }
    return null;
  }

  /// Hash the bytes the node already staged and compare them with the saved
  /// image's prefix. Called on resume, before any more ops are sent: a match
  /// proves the saved frame stream still lines up with the node's flash.
  Future<String?> verifyStagedPrefix(Contact t, int written) async {
    final image = _selectedImage;
    final link = _link;
    if (image == null || link == null || written > image.length) {
      return 'The saved firmware could not be checked against the repeater.';
    }
    try {
      final client = BlockHashClient(
        link: link,
        contact: t,
        staged: true,
        // Live-mesh replies can be slow; a longer window and one extra
        // retry avoid a false "no answer" on an otherwise good session.
        timeout: const Duration(seconds: 15),
        retries: 4,
        timing: await _timingFor(t),
      );
      // The node caps one hash range at 32 KB and the offset/length must be
      // 4-byte aligned. A single request for a whole staged image is always
      // rejected, so verify in 32 KB chunks. Two ranges per exchange keeps the
      // report small enough for the companion's 165-byte radio payload even
      // when it prefixes the reply with the sender's public key; four ranges
      // produce a report the companion cannot deliver.
      const rangesPerQuery = 2;
      final end = (written ~/ blockHashAlign) * blockHashAlign;
      var at = 0;
      while (at < end) {
        final ranges = <BlockHashRange>[];
        while (ranges.length < rangesPerQuery && at < end) {
          final len = (end - at).clamp(0, blockHashMaxRange);
          ranges.add(BlockHashRange(at, len));
          at += len;
        }
        final report = await client.query(ranges);
        if (report.results.length != ranges.length) {
          return 'The repeater could not read back its staged bytes.';
        }
        for (var i = 0; i < ranges.length; i++) {
          final result = report.results[i];
          if (!result.ok || result.offset != ranges[i].offset) {
            return 'The repeater could not read back its staged bytes.';
          }
          final expected = sha256List(Uint8List.sublistView(
              image, ranges[i].offset, ranges[i].offset + ranges[i].length));
          if (bytesToHex(result.sha256) != bytesToHex(expected)) {
            return 'The repeater holds different bytes than the saved '
                'firmware. Start a new update.';
          }
        }
      }
      return null;
    } on BlockHashException catch (_) {
      return 'The repeater did not answer the staged-bytes check. '
          'Tap Check again.';
    } catch (_) {
      return 'Could not check the staged bytes. Tap Check again.';
    }
  }

  /// Load the image and radio choice recorded with an interrupted update.
  /// Returns null on success or a message explaining what is missing.
  Future<String?> restoreResumeSelection(ResumePlan plan) async {
    // Facts recovered for an earlier plan must not survive a restore that
    // fails, or they would pose as this plan's selection.
    _clearRecoveredSelection();
    final sha = plan.imageSha256.toLowerCase();
    LibraryEntry? entry;
    for (final e in libraryEntries) {
      if (e.sha256.toLowerCase() == sha) {
        entry = e;
        break;
      }
    }
    if (entry == null) {
      // An observer download needs no local bytes to apply: the repeater
      // holds the verified image, and the plan's SHA-256, size and version
      // are enough to prove the result after the reboot.
      if (plan.onlineFetch && sha.length == 64) {
        selectedAsset = null;
        selectedLibraryEntry = null;
        selectedBoardOverride = null;
        needsBoardForImage = false;
        _selectedImage = null;
        clearComparison();
        imageError = null;
        _setRecoveredSelection(plan);
      } else {
        return 'The firmware image for this update is no longer on this device. '
            'Save it again to continue.';
      }
    } else {
      await selectLibraryEntryForUpdate(entry);
      if (_selectedImage == null) {
        if (plan.onlineFetch && sha.length == 64) {
          imageError = null;
          _setRecoveredSelection(plan);
        } else {
          return 'The saved firmware image could not be read.';
        }
      }
    }
    radioPlan = RadioPlan(
      mode: RadioMode
          .values[plan.radioMode.clamp(0, RadioMode.values.length - 1)],
      preset: plan.radioPreset,
      // plan.radioDurationMinutes is legacy: chunks are automatic now.
    );
    _enabledRadio2ForUpdate = plan.enabledRadio2ForUpdate;
    manualRoutePath = plan.manualRoutePath;
    // Node facts the sign-in probe would have read, recovered from the
    // record when this session reconnected (which clears them) or the app
    // restarted. The saved values are the plan node's own; when neither
    // the session nor the record has the factor, a live duty-cycle read
    // at transfer time fills it in.
    if (plan.livePreset != null) nodePreset = plan.livePreset;
    if (plan.nodeDutyCycle != null) {
      nodeDutyCycle = plan.nodeDutyCycle;
    }
    return null;
  }

  /// Reconnect, sign in and ask the repeater how much of a saved update its
  /// staged session still holds. The node is the authority: anything below
  /// `next_expected` was committed and must not be sent again.
  Future<void> prepareResume({required String password}) async {
    final plan = resumePlan;
    if (plan == null) return;
    resumeBusy = true;
    resumeCheck = ResumeCheck.checking;
    resumeProblem = null;
    notifyListeners();
    try {
      final factory = resumeControllerFactory;
      final controller = factory != null
          ? factory(plan)
          : ResumeController(
              plan: plan,
              connect: () async {
                final link = _link;
                if (connectionPhase == ConnectionPhase.connected &&
                    !linkDown &&
                    link != null &&
                    link.currentState == LinkState.connected) {
                  return null;
                }
                // The session thinks it is connected but its link dropped:
                // recover in place first so resume does not fail with
                // "not connected" on every check.
                if (connectionPhase == ConnectionPhase.connected && linkDown) {
                  try {
                    await reconnect();
                    if (connectionPhase == ConnectionPhase.connected &&
                        !linkDown &&
                        _link?.currentState == LinkState.connected) {
                      return null;
                    }
                  } catch (_) {
                    // Fall back to the saved plan's own connection details.
                  }
                }
                if (plan.transportKind == 'ble' && plan.bleDeviceId != null) {
                  await connectBle(BluetoothDevice.fromId(plan.bleDeviceId!));
                } else {
                  await connectTcp(host: plan.tcpHost, port: plan.tcpPort);
                }
                return connectionPhase == ConnectionPhase.connected && !linkDown
                    ? null
                    : (connectError ?? 'Could not reconnect to the companion.');
              },
              findContact: (pub) => _contactFor(pub),
              login: (t, pw) async {
                final result = await _client!.login(t, pw);
                return (ok: result.ok, admin: result.isAdmin);
              },
              // A sign-in timeout on the current preset makes the
              // controller look for the repeater on the plan's saved
              // channels. The companion's own records stay untouched:
              // tuning here never overwrites the live preset facts.
              tuneToPreset: (preset) async {
                final link = _link;
                if (link == null) throw StateError('no companion link');
                log_('checking for the repeater on ${preset.label}');
                await _tuneCompanionRadio(link, preset);
              },
              companionPresetNow: () async {
                final link = _link;
                if (link == null) return companionPreset;
                try {
                  return await _liveParams(link);
                } catch (_) {
                  return companionPreset;
                }
              },
              restoreSelection: restoreResumeSelection,
              nodeInfo: (t) async {
                try {
                  final info = await queryNodeInfo(
                    _link!,
                    t,
                    timeout: const Duration(seconds: 5),
                    timing: await _timingFor(t),
                  );
                  nodeInfo = info;
                  return info;
                } catch (_) {
                  nodeInfo = null;
                  return null;
                }
              },
              status: (t) async {
                final s = await _flow!.status(t);
                resumeStatus = s;
                nodeStatus = s;
                return s;
              },
              nextExpected: (t) async =>
                  _flow!.nextExpected(t, timing: await _timingFor(t)),
              nodeStatus: (t) async =>
                  _flow!.nodeStatus(t, timing: await _timingFor(t)),
              verifyStaged: verifyStagedPrefix,
            );
      final decision = await controller.check(password);
      adminPassword = password;
      if (decision.target != null) target = decision.target;
      resumeCheck = decision.check;
      resumeProblem = decision.problem;
      resumeNextExpected = decision.nextExpected;
    } catch (e) {
      resumeCheck = ResumeCheck.unavailable;
      resumeProblem = '$e';
    } finally {
      resumeBusy = false;
      notifyListeners();
    }
  }

  /// Continue a saved op stream from the node's watermark.
  Future<void> resumeTransfer() async {
    final plan = resumePlan;
    final next = resumeNextExpected;
    if (plan == null || next == null) {
      throw StateError('resume is not ready');
    }
    verifyMatched = false;
    rolledBack = false;
    await runUpdate(version: plan.version, resume: ResumeRun(plan, next));
  }

  /// The upload finished before the app died; only the apply is left.
  void finishResumeApply() {
    if (resumePlan?.onlineFetch == true) {
      setOtaMethod(OtaMethod.onlineFetch);
    }
    updatePhase = UpdatePhase.readyToApply;
    log_('the repeater already holds the verified image: ready to apply');
    notifyListeners();
  }

  /// Discard a saved update and clear the repeater's staged slot, so the
  /// operator can pick a different firmware.
  Future<void> cancelResume() async {
    final t = target;
    final flow = _flow;
    if (t != null && flow != null) {
      final status = await flow.status(t);
      if (status != null &&
          (status.state == OtaPhase.staging ||
              status.state == OtaPhase.ready)) {
        await flow.abortQuietly(t);
      }
    }
    await _discardResumeRecord();
    updatePhase = UpdatePhase.idle;
    verifyMatched = false;
    rolledBack = false;
    log_('resume cancelled: staged image discarded');
  }

  /// Tune the companion to [preset]. A retune can drop the companion link
  /// (the device reboots, or a BLE reply times out and the link tears
  /// itself down): the passive reconnect armed in [_onLinkState] then
  /// brings the same link back, and the change is verified against the
  /// companion's own report before it is written again. Stock firmware
  /// saves the preset before touching the radio, so a rebooted companion
  /// usually already reports [preset] and no second write is needed.
  Future<void> _tuneCompanionRadio(RadioLink link, LoRaPreset preset) async {
    final params = _paramsFor(preset);
    final deadline = DateTime.now().add(companionReturnTimeout);
    var interrupted = false;
    while (true) {
      try {
        if (!interrupted) {
          await link.setRadioParams(params);
          return;
        }
        final now = await link.radioParams();
        if (now.frequencyHz == params.frequencyHz &&
            now.bandwidthHz == params.bandwidthHz &&
            now.spreadingFactor == params.spreadingFactor &&
            now.codingRate == params.codingRate) {
          log_('companion already on ${preset.label}');
          return;
        }
        await link.setRadioParams(params);
        return;
      } on DeviceCommandError catch (e) {
        if (!e.mayHaveApplied) rethrow;
        if (!interrupted) {
          interrupted = true;
          log_('companion radio change interrupted ($e): '
              'waiting for the companion to return');
        }
        final remaining = deadline.difference(DateTime.now());
        if (remaining <= Duration.zero) rethrow;
        // A write can fail before the platform reports the disconnect, so a
        // cached "connected" state is not proof the link is usable: retry
        // the read shortly, and when the link is down wait for the passive
        // reconnect it just armed.
        if (link.currentState == LinkState.connected) {
          await Future<void>.delayed(const Duration(milliseconds: 200));
        } else {
          try {
            await link.state
                .firstWhere((s) => s == LinkState.connected)
                .timeout(remaining);
          } on TimeoutException {
            rethrow;
          }
        }
      }
    }
  }

  /// Arm the temporary channel on the node. Returns true when the
  /// companion was already tuned to [preset] by the retry below.
  ///
  /// The first attempt goes out on the live channel. When an earlier
  /// attempt was interrupted after the node moved but before it was told
  /// to move back, the node is still on the temporary preset and cannot
  /// hear the live channel: tune the companion to the temporary preset
  /// and ask again there (the node accepts a fresh `tempradio` command
  /// at any time, so this renews the stranded window instead of fighting
  /// it). A definite refusal is an answer and is not retried elsewhere.
  Future<bool> _armTempRadio(Contact t, LoRaPreset preset) async {
    final link = _link!;
    final command = radioPlan.tempRadioCommand;
    final timeout = tempArmFirstTimeout ??
        (await _timingFor(t))?.cliTimeout() ??
        const Duration(seconds: 45);
    try {
      await _nodeCommand(t, command, timeout: timeout);
      log_('node moved to ${preset.label} for '
          '${RadioPlan.tempRadioChunkMinutes} min');
      return false;
    } catch (e) {
      if (e is UpdateFlowException && e.deviceReply != null) rethrow;
    }
    log_('repeater did not answer on the live channel: trying the '
        'temporary channel (${preset.label})');
    await _tuneCompanionRadio(link, preset);
    try {
      await _nodeCommand(t, command);
    } catch (_) {
      final live = _restorePreset;
      if (live != null) {
        try {
          await _tuneCompanionRadio(link, live);
        } catch (_) {}
      }
      throw UpdateFlowException(
          'the repeater did not answer on the live channel or the '
          'temporary channel (${preset.label})');
    }
    log_('repeater answered on the temporary channel: window renewed');
    return true;
  }

  /// Move the repeater and/or the companion onto the transfer preset. Both
  /// firmware CLIs defer the retune for ~2 s so their reply leaves first.
  Future<void> _applyRadioPlan(Contact t) async {
    final link = _link;
    final flow = _flow;
    final preset = radioPlan.preset;
    if (link == null || flow == null || preset == null) {
      throw UpdateFlowException('no link for the radio settings');
    }
    _radioMoved = false;
    // Prefer the node's own live preset: a passive reconnect during the arm
    // may have refreshed companionPreset from the temporary preset.
    _restorePreset = nodePreset ?? companionPreset ?? await _liveParams(link);
    // Save the companion's stored route before the zero-hop push below
    // overwrites it, so restore can put it back.
    _savedContactPathLen = t.outPathLen;
    _savedContactPath = Uint8List.fromList(t.outPath);
    var companionTuned = false;
    if (radioPlan.mode == RadioMode.radio2) {
      if (radio2Enabled == true) {
        // Leave the node's own radio2 configuration alone; the app uses the
        // preset the node reported in `radio2 status`.
        log_('radio2 already enabled: reusing its preset ${preset.label}');
      } else {
        await _nodeCommand(
          t,
          radioPlan.radio2Command,
          describeError: (reply) =>
              describeRadio2Error(reply, command: Radio2Command.preset),
        );
        _radioMoved = true;
        _enabledRadio2ForUpdate = true;
        log_('radio2 enabled on the node: ${preset.label}');
      }
    } else {
      companionTuned = await _armTempRadio(t, preset);
      _radioMoved = true;
    }
    // The companion is connected over BLE/TCP, so its preset can simply be
    // written — no tempradio timer, and stock companion firmware has no such
    // CLI command. A refused write throws out of setRadioParams. The
    // temporary-channel retry already tuned it when it ran.
    if (!companionTuned) {
      await _tuneCompanionRadio(link, preset);
      log_('companion tuned to ${preset.label}');
    }
    _radioMoved = true;
    // Binary requests carry no per-packet path, so the companion would
    // otherwise keep routing on the saved live-mesh path, and the relays
    // on that path are not listening on this preset. Push zero-hop into
    // the companion as well and mirror it locally. A failed push fails
    // the arm, so runUpdate's finally restores the radios and the route.
    await link.setContactPath(t, path: const [], encodedPathLen: 0);
    t
      ..outPathLen = 0
      ..outPath = Uint8List(0);
    log_('companion route to ${t.name} is zero-hop for the private channel');
    // The repeater retunes 2 s after queueing its CLI reply.
    await Future<void>.delayed(const Duration(seconds: 3));
  }

  /// Wait briefly for a dropped companion link to come back, so a
  /// restore command can still be sent while both radios are on the
  /// temporary preset. Best effort: on timeout the caller proceeds and
  /// logs the outcome it actually got.
  Future<void> _waitForCompanionLink(RadioLink? link) async {
    if (link == null || link.currentState == LinkState.connected) return;
    try {
      await link.state
          .firstWhere((s) => s == LinkState.connected)
          .timeout(companionReturnTimeout);
    } catch (_) {}
  }

  /// Undo [_applyRadioPlan]. Best effort: the transfer already succeeded or
  /// failed, and a radio that stays off-mesh for a few minutes reverts by
  /// itself (the temporary presets are time-boxed on both ends).
  Future<void> _restoreRadioPlan(Contact t) async {
    final link = _link;
    final live = _restorePreset ?? companionPreset;
    try {
      if (_enabledRadio2ForUpdate) {
        // The node must leave radio2 before the companion leaves the shared
        // preset, so the reply has a chance to get out.
        final reply = await _nodeCommandOrNull(t, 'radio2 off');
        _enabledRadio2ForUpdate = false;
        final acknowledged =
            reply != null && reply.trim().toLowerCase().startsWith('ok');
        // Only believe radio2 is off when the node said so; a lost reply leaves
        // the question open rather than recording a false "off".
        radio2Enabled = acknowledged ? false : null;
        log_(acknowledged
            ? 'radio2 turned back off'
            : 'radio2 restore not acknowledged: check the node');
      } else if (radioPlan.mode == RadioMode.tempRadio && live != null) {
        // Send the original preset back, short-lived, so the mesh recovers
        // now instead of when the timer expires. Wait for the companion
        // link first: a pause is often caused by that link dropping, and
        // the companion (still on the temporary preset, like the node)
        // returning mid-restore is the chance to reach the node at all.
        // Sending into the dead link and then tuning the companion to
        // live strands the repeater on the temporary channel silently.
        await _waitForCompanionLink(link);
        final reply = await _nodeCommandOrNull(t, 'tempradio ${live.cli},1');
        final text = (reply ?? '').trim().toLowerCase();
        final acknowledged =
            text.isNotEmpty && text.contains('ok') && !text.contains('err');
        if (acknowledged) {
          log_('repeater switched back to the live channel');
        } else {
          final armedMs = tempRadioRenewal.armedAt?.millisecondsSinceEpoch ??
              resumePlan?.tempArmedAt;
          log_(armedMs == null
              ? 'repeater did not acknowledge switching back: it stays '
                  'on the temporary channel until its window expires '
                  '(within 15 minutes)'
              : 'repeater did not acknowledge switching back: it stays '
                  'on the temporary channel until about '
                  '${RadioPlan.clockOf(RadioPlan.tempRevertsAt(armedMs))}');
        }
      }
    } finally {
      if (link != null && live != null) {
        try {
          await _tuneCompanionRadio(link, live);
          // Keep the session's recorded live preset truthful: a passive
          // reconnect during the arm may have seen the temporary preset.
          companionPreset = live;
          log_('companion back on ${live.label}');
        } catch (e) {
          log_('companion radio restore failed: $e');
        }
        // The repeater's revert is deferred ~2 s; don't talk to it on the
        // live preset before that tick has run.
        await Future<void>.delayed(const Duration(seconds: 3));
      }
    }
    // Put the saved live-mesh route back, in the companion and locally.
    // This runs after the node restore commands above, which still had
    // to travel zero-hop on the private preset. Best effort like the
    // radio restore: a failure is logged, never raised over the outcome
    // the transfer already reached.
    final savedPathLen = _savedContactPathLen;
    final savedPath = _savedContactPath;
    if (savedPathLen != null && savedPath != null) {
      try {
        if (link != null) {
          // -1 is the local form of the 0xFF no-route byte; both link
          // implementations encode it back when they write the record.
          final restoreLen = savedPathLen == 0xFF ? -1 : savedPathLen;
          await link.setContactPath(t,
              path: savedPath, encodedPathLen: restoreLen);
          t
            ..outPathLen = restoreLen
            ..outPath = Uint8List.fromList(savedPath);
          log_('saved route to ${t.name} restored on the companion');
        }
      } catch (e) {
        log_('saved route restore failed: $e');
      } finally {
        _savedContactPathLen = null;
        _savedContactPath = null;
      }
    }
    _radioMoved = false;
    _restorePreset = null;
    notifyListeners();
  }

  /// Extend the repeater's temporary radio window at a window boundary.
  /// Called from inside the transfer engine so no op is in flight while the
  /// node retunes. The node applies the preset about 2 s after the CLI
  /// reply, so after a successful renewal we wait 3 s, exactly as the
  /// initial arm in [_applyRadioPlan] does, before the next window is sent
  /// into the retune.
  Future<void> _renewTempRadioIfNeeded(Contact t) async {
    if (radioPlan.mode != RadioMode.tempRadio) return;
    final preset = radioPlan.preset;
    if (preset == null) return;
    await tempRadioRenewal.maybeRenew(renew: () async {
      try {
        await _nodeCommand(
            t,
            RadioPlan(mode: RadioMode.tempRadio, preset: preset)
                .tempRadioCommand);
        log_(
            'temporary channel renewed for ${RadioPlan.tempRadioChunkMinutes} min');
        // The repeater retunes 2 s after queueing its CLI reply.
        await Future<void>.delayed(const Duration(seconds: 3));
        return true;
      } catch (e) {
        log_('temporary channel renewal failed '
            '(${tempRadioRenewal.failures + 1}/2): $e');
        return false;
      }
    });
  }

  Future<void> _nodeCommand(Contact t, String command,
      {Duration? timeout, String Function(String)? describeError}) async {
    final reply = await _flow!.client
        .remoteCli(t, command, timeout: timeout ?? const Duration(seconds: 45));
    if (reply.trim().toLowerCase().startsWith('err') ||
        reply.toLowerCase().contains('error')) {
      throw UpdateFlowException('the node refused "$command"',
          deviceReply: describeError == null ? reply : describeError(reply));
    }
  }

  Future<String?> _nodeCommandOrNull(Contact t, String command) async {
    try {
      return await _flow!.client
          .remoteCli(t, command, timeout: const Duration(seconds: 10));
    } catch (_) {
      return null;
    }
  }

  /// Commit: `ota apply` → node reboots into the new image.
  Future<void> applyAndVerify({required String expectedVersion}) async {
    if (_applyRunning) {
      throw StateError('an apply is already running');
    }
    _applyRunning = true;
    try {
      await _applyAndVerify(expectedVersion: expectedVersion);
    } finally {
      _applyRunning = false;
    }
  }

  Future<void> _applyAndVerify({required String expectedVersion}) async {
    final t = target;
    final flow = _flow;
    if (t == null || flow == null) throw StateError('no target');
    final image = selectedImage;
    // Online fetch needs no local file, so the selection supplies the digest
    // and size the node verified while downloading.
    final shaHex = selectedSha256;
    final expectedSha = image != null
        ? sha256List(image)
        : (shaHex == null ? null : hexToBytes(shaHex));
    final expectedSize = image?.length ?? selectedImageSize ?? 0;
    verificationLevel = VerificationLevel.hash;
    verifyMatched = false;
    rolledBack = false;
    applyOutcome = null;
    updatePhase = UpdatePhase.applying;
    notifyListeners();

    // The apply reply can be lost when the node reboots before sending it.
    // Only retry when it was NOT acknowledged AND the node still reports the
    // verified staged image: re-applying a node that already flipped the
    // partition would flip it back to the old image.
    const maxAttempts = 3;
    try {
      for (var attempt = 1; attempt <= maxAttempts; attempt++) {
        late bool acknowledged;
        try {
          if (_wifiOpsActive && wifiOtaUrl != null) {
            final client = wifiOpsClientFactory ?? WifiOtaOpsClient();
            try {
              await client.apply(wifiOpsBase(wifiOtaUrl!));
              acknowledged = true;
            } on WifiOtaOpsException catch (e) {
              // The node reboots before it can answer over WiFi either.
              // A lost reply is unknown outcome, decided by the hash below.
              acknowledged = false;
              log_('apply not acknowledged (${e.friendly})');
            }
          } else {
            acknowledged = await flow.apply(t);
          }
        } catch (e) {
          updatePhase = UpdatePhase.failed;
          notifyListeners();
          rethrow;
        }
        log_(acknowledged
            ? 'applied: node is rebooting'
            : 'apply not acknowledged (attempt $attempt/$maxAttempts)');
        updatePhase = UpdatePhase.verifying;
        notifyListeners();

        // `ota apply` leaves the state Ready in RAM until the reboot. Give an
        // unacknowledged node time to come back before believing its status.
        if (!acknowledged) {
          await Future<void>.delayed(const Duration(seconds: 8));
        }
        // A hung image gets three 60 s trial boots under the nRF52 hardware
        // watchdog before Stage0 restores the previous image. Wait the whole
        // window so the rollback is reported, not an unknown outcome. A lost
        // apply reply resolves sooner whenever the node still reports the
        // staged slot, so this cap only matters while the node is unreachable.
        final outcome = await flow.awaitApplyOutcome(
          t,
          adminPassword,
          expectedVersion,
          expectedImageSha256: expectedSha,
          expectedSize: expectedSize,
          timeout: const Duration(seconds: 300),
        );
        applyOutcome = outcome;
        if (outcome == ApplyOutcome.verified) {
          verifyMatched = true;
          updatePhase = UpdatePhase.done;
          await _discardResumeRecord();
          notifyListeners();
          return;
        }
        if (outcome == ApplyOutcome.stagedNotApplied && attempt < maxAttempts) {
          log_('staged image still ready: retrying apply '
              '(${attempt + 1}/$maxAttempts)');
          await Future<void>.delayed(const Duration(seconds: 3));
          continue;
        }
        break;
      }
      verifyMatched = false;
      updatePhase = UpdatePhase.failed;
      // Keep the resume record: for `stagedNotApplied` the recovery screen
      // can still commit this verified image without uploading it again.
      notifyListeners();
    } finally {
      await _leaveHotspot();
    }
  }

  /// Roll back the freshly applied update. We cannot know the previous
  /// version string on this node, so [verifyMatched] after a rollback means
  /// only that the node answered admin CLI again — [rolledBack] is what the UI
  /// reports, never "the sent image is running".
  Future<void> rollback() async {
    if (_applyRunning) {
      throw StateError('an apply is already running');
    }
    _applyRunning = true;
    try {
      final t = target;
      final flow = _flow;
      if (t == null || flow == null) throw StateError('no target');
      updatePhase = UpdatePhase.applying;
      notifyListeners();
      await flow.rollback(t);
      updatePhase = UpdatePhase.verifying;
      notifyListeners();
      final ok = await flow.awaitVersion(t, adminPassword, '');
      verifyMatched = ok;
      rolledBack = ok;
      updatePhase = ok ? UpdatePhase.done : UpdatePhase.failed;
      notifyListeners();
    } finally {
      _applyRunning = false;
    }
  }

  void log_(String message) {
    final ts = DateTime.now().toIso8601String().substring(11, 19);
    log.add('[$ts] $message');
    // Cap well above any single transfer's line count (window changes are
    // the bulk of it), so the opening lines a pasted log is triaged by
    // are never evicted mid-run.
    if (log.length > 2000) log.removeRange(0, log.length - 2000);
    notifyListeners();
  }

  /// Hop count for the transfer estimate: the manual path when one is
  /// entered, else the stored DIRECT hops, else zero-hop.
  int _estimateHops(Contact t) {
    final entered = manualRoutePath.trim();
    if (entered.isNotEmpty) {
      try {
        final route = OtaRoute.parsePathList(entered);
        return otaRouteHopCount(route);
      } catch (_) {
        return 0; // Review surfaces the parse error; an estimate must not.
      }
    }
    if (!t.hasDirectRoute) return 0;
    return PathUtils.getHashCount(t.outPathLen);
  }

  OtaRoute _routeFor(Contact t) {
    final entered = manualRoutePath.trim();
    if (entered.isNotEmpty) {
      try {
        manualRouteError = null;
        return OtaRoute.parsePathList(entered);
      } catch (e) {
        manualRouteError = '$e';
        rethrow;
      }
    }
    if (t.hasDirectRoute) {
      return OtaRoute.fromContactPath(
        outPathLen: t.outPathLen,
        outPath: t.outPath,
      );
    }
    // No known route: zero-hop DIRECT (works for a node on the same radio;
    // the firmware drops everything not routable). The review screen warns.
    return OtaRoute.zeroHop();
  }

  /// A version-ish label for a hand-picked `.bin`: its file name without the
  /// directory and extension.
  static String _versionFromFileName(String fileName) {
    var name = fileName.split(RegExp(r'[/\\]')).last;
    if (name.toLowerCase().endsWith('.bin')) {
      name = name.substring(0, name.length - 4);
    }
    return name.isEmpty ? 'custom' : name;
  }

  static Uint8List sha256List(List<int> data) =>
      Uint8List.fromList(sha256.convert(data).bytes);
}

/// Transport adapter used by the shared ops transfer loop. Both WiFi HTTP
/// and direct BLE GATT feed the same status/stage/window/poll pipeline.
class _OpsPlanCacheEntry {
  const _OpsPlanCacheEntry({
    required this.transportKey,
    required this.targetId,
    required this.imageShaHex,
    required this.runningShaHex,
    required this.diff,
    required this.plan,
    required this.localPlan,
    required this.baseImage,
  });

  final String transportKey;
  final int targetId;
  final String imageShaHex;
  final String runningShaHex;
  final RemoteDiffResult diff;
  final OpsWirePlan plan;
  final bool localPlan;
  final Uint8List? baseImage;
}

class _DirectOpsPlan {
  const _DirectOpsPlan({
    required this.upToDate,
    required this.plan,
    required this.diff,
  });

  final bool upToDate;
  final OpsWirePlan? plan;
  final RemoteDiffResult? diff;
}

class _OpsTransport {
  _OpsTransport({
    required this.label,
    required this.status,
    required this.stage,
    required this.postOps,
    required this.query,
    required this.abort,
    required this.describeError,
    required this.setProblem,
    required this.setProgress,
    required this.onReady,
    this.isMissing,
  });

  final String label;
  final Future<String> Function() status;
  final Future<String> Function({
    required int size,
    required String shaHex,
    required String version,
  }) stage;
  final Future<OtaOpsReply> Function(List<Uint8List> frames) postOps;
  final Future<Uint8List> Function(Uint8List frame) query;
  final Future<String> Function() abort;
  final String Function(Object error) describeError;
  final bool Function(Object error)? isMissing;
  final void Function(String? message) setProblem;
  final void Function(double value) setProgress;
  final void Function() onReady;

  bool missing(Object error) => isMissing?.call(error) ?? false;
}

/// A firmware version this device has images for: the offline view's unit.
///
/// Versions are downloaded whole (every board's image), so the operator picks
/// a version, not a device. Imported `.bin` files are not versions — they
/// have no release to be complete against — so only GitHub downloads appear
/// here. [complete] is meaningful when the catalog still knows the release
/// ([known]).
class OfflineVersion {
  const OfflineVersion({
    required this.version,
    this.tag,
    required this.entries,
    required this.complete,
    required this.known,
    required this.isDev,
    required this.totalAssets,
  });

  final String version;

  /// The release tag (e.g. `v1.1.0-rc5`) when the catalog knows it; versions
  /// are the unit the user thinks in. Null without a catalog.
  final String? tag;
  final List<LibraryEntry> entries;
  final bool complete;
  final bool known;
  final bool isDev;

  /// How many images the whole version has; equal to [entries.length] when
  /// the catalog is unavailable.
  final int totalAssets;
}

/// Whether a transfer uses selective acks, and the log line that says so. A
/// node that never answered the handshake is told apart from one without the
/// feature, because the first is a lost frame and the second is old firmware.
(bool, String) selectiveAckFor(OtaNodeInfo? info) =>
    selectiveAckForFeatures(info?.features);

/// [selectiveAckFor] over a raw feature mask (see [transferGateFeatures]).
(bool, String) selectiveAckForFeatures(int? features) {
  if (features == null) {
    return (
      false,
      'selective acks: off (the node did not answer the handshake)'
    );
  }
  if (features & otaFeatSack == 0) {
    return (false, 'selective acks: off (this node does not support them)');
  }
  return (true, 'selective acks: on');
}
