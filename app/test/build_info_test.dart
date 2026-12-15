import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:meshcore_repeater_manager/app_state.dart';
import 'package:meshcore_repeater_manager/build_info.dart';

/// The fallback version compiled into a plain `flutter run` or test build
/// must say the same thing pubspec.yaml says; scripts/build.sh injects
/// the pubspec value over it, and bump_version.sh updates both at release
/// time. If this drifts, the app starts telling support reports a stale
/// version.
void main() {
  test('the fallback version matches pubspec.yaml', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    final match = RegExp(
      r'^version:\s*([0-9]+\.[0-9]+\.[0-9]+)',
      multiLine: true,
    ).firstMatch(pubspec);
    expect(match, isNotNull, reason: 'pubspec.yaml must declare a version');
    expect(BuildInfo.version, match!.group(1));
  });

  test('describe names the version, with the commit when known', () {
    expect(
      BuildInfo.describe(version: '1.5.2'),
      'MeshCoreRepeaterManager 1.5.2',
    );
    expect(
      BuildInfo.describe(version: '1.5.2', commit: '6f445d4d1234'),
      'MeshCoreRepeaterManager 1.5.2 (commit 6f445d4d1234)',
    );
    expect(
      BuildInfo.describe(version: '1.5.2', commit: '6f445d4d1234', dirty: true),
      'MeshCoreRepeaterManager 1.5.2 (commit 6f445d4d1234, dirty)',
    );
  });

  test('label is the plain display form', () {
    expect(BuildInfo.label, 'MeshCoreRepeaterManager ${BuildInfo.version}');
  });

  test('starting an update writes the build label into the log', () async {
    final app = AppState();

    // No target selected, so the run fails at once; the label is logged
    // before that, which is exactly the line a pasted log is triaged by.
    await expectLater(app.runUpdate(version: 'v1.0.0'), throwsStateError);

    expect(app.log.join('\n'), contains(BuildInfo.logLabel));
  });
}
