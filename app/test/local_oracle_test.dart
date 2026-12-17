import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meshcore_repeater_manager/services/firmware_library.dart';
import 'package:meshcore_repeater_manager/services/github_source.dart';
import 'package:meshcore_repeater_manager/services/local_oracle.dart';
import 'package:ota_core/ota_core.dart';

import 'support.dart';

Uint8List _shaOf(List<int> bytes) =>
    Uint8List.fromList(sha256.convert(bytes).bytes);

void main() {
  const env = 'Xiao_S3_WIO_repeater_observer';
  final base = Uint8List.fromList(List.generate(4096, (i) => i % 251));
  final target = Uint8List.fromList([
    ...base.sublist(0, 2000),
    1,
    2,
    3,
    4,
    5,
    ...base.sublist(2000),
  ]);

  LocalOracle oracle({
    required FakeLibrary library,
    Catalog? catalog,
    bool offline = false,
    Future<Uint8List> Function(FirmwareAsset)? download,
  }) =>
      LocalOracle(
        openLibrary: () async => library,
        catalogProvider: () async => catalog,
        offline: () => offline,
        downloadAsset: download,
      );

  group('findBaseImage', () {
    test('library hit by exact SHA-256, no download', () async {
      final library = FakeLibrary()
        ..addImage(base, env: env, version: 'v1.19.0');
      var downloads = 0;
      final logs = <String>[];
      final found = await oracle(
        library: library,
        download: (a) async {
          downloads++;
          return target;
        },
      ).findBaseImage(
        nodeInfo:
            nodeInfo(runningSha256: _shaOf(base), runningVersion: 'v1.19.0'),
        env: env,
        log: logs.add,
      );
      expect(found, base);
      expect(downloads, 0);
      expect(logs, ['local base found: planning on this device']);
    });

    test('corrupt library bytes fall through to the catalog', () async {
      final other = Uint8List.fromList([9, 9, 9]);
      final library = FakeLibrary();
      // Entry claims base's SHA but stores other bytes: must not be trusted.
      library.add(
        LibraryEntry(
          id: 'x',
          fileName: 'x.bin',
          env: env,
          version: 'v1.19.0',
          origin: 'import',
          size: other.length,
          sha256: sha256.convert(base).toString(),
          added: DateTime(2026),
        ),
        other,
      );
      final cat = catalog([
        release('v1.19.0', images: [asset(env, 'v1.19.0')]),
      ]);
      final found = await oracle(
        library: library,
        catalog: cat,
        download: (a) async => base,
      ).findBaseImage(
        nodeInfo:
            nodeInfo(runningSha256: _shaOf(base), runningVersion: 'v1.19.0'),
        env: env,
      );
      expect(found, base);
    });

    test('offline never downloads', () async {
      var downloads = 0;
      final cat = catalog([
        release('v1.19.0', images: [asset(env, 'v1.19.0')]),
      ]);
      final found = await oracle(
        library: FakeLibrary(),
        catalog: cat,
        offline: true,
        download: (a) async {
          downloads++;
          return base;
        },
      ).findBaseImage(
        nodeInfo:
            nodeInfo(runningSha256: _shaOf(base), runningVersion: 'v1.19.0'),
        env: env,
      );
      expect(found, isNull);
      expect(downloads, 0);
    });

    test('catalog fetch verifies, caches in library, then hits cache',
        () async {
      final library = FakeLibrary();
      var downloads = 0;
      final cat = catalog([
        release('v1.19.0', images: [asset(env, 'v1.19.0')]),
      ]);
      final o = oracle(
        library: library,
        catalog: cat,
        download: (a) async {
          downloads++;
          return base;
        },
      );
      final info =
          nodeInfo(runningSha256: _shaOf(base), runningVersion: 'v1.19.0');
      expect(await o.findBaseImage(nodeInfo: info, env: env), base);
      expect(downloads, 1);
      expect(await library.list(), hasLength(1));
      // Second lookup is served from the oracle/library, not the network.
      expect(await o.findBaseImage(nodeInfo: info, env: env), base);
      expect(downloads, 1);
    });

    test('downloaded bytes with the wrong hash are refused', () async {
      final cat = catalog([
        release('v1.19.0', images: [asset(env, 'v1.19.0')]),
      ]);
      final found = await oracle(
        library: FakeLibrary(),
        catalog: cat,
        download: (a) async => target, // wrong SHA for this node
      ).findBaseImage(
        nodeInfo:
            nodeInfo(runningSha256: _shaOf(base), runningVersion: 'v1.19.0'),
        env: env,
      );
      expect(found, isNull);
    });

    test('no catalog asset for (version, env) falls back', () async {
      final cat = catalog([
        release('v9.9.9', images: [asset(env, 'v9.9.9')]),
      ]);
      final found = await oracle(
        library: FakeLibrary(),
        catalog: cat,
        download: (a) async => base,
      ).findBaseImage(
        nodeInfo:
            nodeInfo(runningSha256: _shaOf(base), runningVersion: 'v1.19.0'),
        env: env,
      );
      expect(found, isNull);
    });

    test('a failing download falls back instead of throwing', () async {
      final cat = catalog([
        release('v1.19.0', images: [asset(env, 'v1.19.0')]),
      ]);
      final found = await oracle(
        library: FakeLibrary(),
        catalog: cat,
        download: (a) async => throw StateError('network down'),
      ).findBaseImage(
        nodeInfo:
            nodeInfo(runningSha256: _shaOf(base), runningVersion: 'v1.19.0'),
        env: env,
      );
      expect(found, isNull);
    });

    test('all-zero running SHA (node could not hash) finds nothing', () async {
      final library = FakeLibrary()
        ..addImage(base, env: env, version: 'v1.19.0');
      final found = await oracle(
        library: library,
        download: (a) async => base,
      ).findBaseImage(
          nodeInfo: nodeInfo(runningSha256: Uint8List(32)), env: env);
      expect(found, isNull);
    });

    test('unknown board env still allows the library tier only', () async {
      final library = FakeLibrary()
        ..addImage(base, env: env, version: 'v1.19.0');
      final found = await oracle(
        library: library,
        download: (a) async => target,
      ).findBaseImage(
        nodeInfo:
            nodeInfo(runningSha256: _shaOf(base), runningVersion: 'v1.19.0'),
        env: null,
      );
      expect(found, base);
    });
  });

  group('planDiff', () {
    final node = RunningImageInfo(
      size: base.length,
      segments: const [],
      sha256: _shaOf(base),
    );
    final o = LocalOracle(
      openLibrary: () async => FakeLibrary(),
      catalogProvider: () async => null,
      offline: () => true,
    );

    test('plans a delta that reassembles the target', () {
      final result = o.planDiff(base: base, image: target, node: node);
      expect(result.upToDate, isFalse);
      expect(result.literalBytes + result.copyBytes, target.length);
      expect(result.copyBytes, greaterThan(0));
      final rebuilt =
          applyDelta(base, result.ops, expectedLength: target.length);
      expect(rebuilt, target);
    });

    test('identical image is up to date with no ops', () {
      final result = o.planDiff(base: base, image: base, node: node);
      expect(result.upToDate, isTrue);
      expect(result.ops, isEmpty);
    });
  });
}
