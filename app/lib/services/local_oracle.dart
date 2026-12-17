import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:mesh_protocol/mesh_protocol.dart';
import 'package:ota_core/ota_core.dart';

import 'firmware_library.dart';
import 'github_source.dart';

/// Tier 1 (bonus) local oracle: when the exact image the node is running is
/// available on this device, plan the delta locally instead of asking the
/// repeater to hash over a hundred blocks of its flash.
///
/// The owner's rule is strict equality only: a base counts when its SHA-256
/// equals the running SHA-256 from `OP_INFO`. Anything looser (same version
/// stamp, same board) stays on the guaranteed Tier 0 path (the repeater-side
/// `OP_BLOCK_HASH`/`OP_BLOCK_FIND` comparison), which is untouched. There is
/// no picker and no operator decision: every failure here returns null and
/// the caller silently falls back to Tier 0.
class LocalOracle {
  LocalOracle({
    required this.openLibrary,
    required this.catalogProvider,
    required this.offline,
    this.downloadAsset,
    this.downloadTimeout = const Duration(seconds: 60),
  });

  final Future<FirmwareLibrary> Function() openLibrary;
  final Future<Catalog?> Function() catalogProvider;

  /// Persisted offline switch. When true the network is never touched here,
  /// matching the rest of the app.
  final bool Function() offline;

  /// Downloads one catalog asset (verified against its published SHA-256 by
  /// `GitHubSource.downloadAsset`). Null disables the online tier.
  final Future<Uint8List> Function(FirmwareAsset asset)? downloadAsset;

  /// Bound on the online fetch, so a dead network cannot block the fallback.
  final Duration downloadTimeout;

  (String, Uint8List)? _cache;

  /// The exact running image for [nodeInfo], or null when it cannot be had.
  ///
  /// Search order: the firmware library (saved releases and imported files
  /// alike, matched by stored SHA-256), then, when not offline, the release
  /// catalog asset for the node's (version, board), downloaded and cached
  /// into the library. Bytes are re-verified against the running SHA-256
  /// before they are used, whatever the source.
  Future<Uint8List?> findBaseImage({
    required OtaNodeInfo nodeInfo,
    required String? env,
    void Function(String)? log,
  }) async {
    final runningSha = nodeInfo.runningSha256;
    if (runningSha.every((b) => b == 0)) {
      log?.call('local base not found: comparing on the repeater');
      return null;
    }
    final shaHex = bytesToHex(runningSha);
    final cached = _cache;
    if (cached != null && cached.$1 == shaHex) {
      log?.call('local base found: planning on this device');
      return cached.$2;
    }
    Uint8List? found;
    try {
      final library = await openLibrary();
      final entry = await library.findBaseForSha(runningSha);
      if (entry != null) {
        final bytes = await library.read(entry);
        if (_matches(bytes, runningSha)) found = bytes;
      }
      if (found == null && !offline() && env != null && downloadAsset != null) {
        found = await _fetchFromCatalog(
          library: library,
          env: env,
          version: nodeInfo.runningVersion,
          runningSha: runningSha,
        );
      }
    } catch (_) {
      found = null; // any failure falls back to Tier 0
    }
    if (found == null) {
      log?.call('local base not found: comparing on the repeater');
      return null;
    }
    _cache = (shaHex, found);
    log?.call('local base found: planning on this device');
    return found;
  }

  Future<Uint8List?> _fetchFromCatalog({
    required FirmwareLibrary library,
    required String env,
    required String version,
    required List<int> runningSha,
  }) async {
    final catalog = await catalogProvider();
    if (catalog == null) return null;
    for (final release in catalog.releases) {
      for (final asset in release.appImages) {
        if (asset.env != env || asset.version != version) continue;
        final downloader = downloadAsset;
        if (downloader == null) return null;
        final bytes = await downloader(asset).timeout(downloadTimeout);
        if (!_matches(bytes, runningSha)) return null;
        // Cache it in the library for the next node/visit. Best effort: a
        // failed save must not lose the image we just verified.
        try {
          await library.importBytes(
            bytes,
            env: env,
            version: version,
            origin: 'github',
            fileName: asset.name,
          );
        } catch (_) {}
        return bytes;
      }
    }
    return null;
  }

  bool _matches(Uint8List bytes, List<int> runningSha) {
    final digest = sha256.convert(bytes).bytes;
    if (digest.length != runningSha.length) return false;
    for (var i = 0; i < digest.length; i++) {
      if (digest[i] != runningSha[i]) return false;
    }
    return true;
  }

  /// Plan [image] as a local delta against a verified [base]. [node] is the
  /// running-image metadata (one exchange), carried into the result so the
  /// rest of the pipeline cannot tell Tier 1 from Tier 0.
  RemoteDiffResult planDiff({
    required Uint8List base,
    required Uint8List image,
    required RunningImageInfo node,
    int queries = 1,
  }) {
    if (node.canHash && _matches(image, node.sha256)) {
      return RemoteDiffResult(
        ops: const [],
        literalBytes: 0,
        copyBytes: 0,
        node: node,
        queries: queries,
        rangesHashed: queries,
        shiftProbeBatches: 0,
        upToDate: true,
      );
    }
    final result = planLocalDelta(base, image);
    return RemoteDiffResult(
      ops: result.ops,
      literalBytes: result.literalBytes,
      copyBytes: result.copyBytes,
      node: node,
      queries: queries,
      rangesHashed: queries,
      shiftProbeBatches: 0,
      upToDate: false,
    );
  }
}
