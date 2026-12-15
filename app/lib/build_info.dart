/// The app's own build identity: shown on the Connect step and written
/// into the update log, so a pasted log can be triaged by app version.
///
/// Scripts/build.sh and scripts/run.sh inject these values through
/// scripts/build_metadata.sh at build time. A plain `flutter run` or a
/// test gets the defaults, which mirror app/pubspec.yaml; a test guard
/// keeps [version] in sync with pubspec, and bump_version.sh updates
/// both together at release time.
abstract final class BuildInfo {
  /// App version name without the build number, e.g. `1.5.2`.
  static const version = String.fromEnvironment(
    'MESHCORE_REPEATER_MANAGER_VERSION',
    defaultValue: '1.5.2',
  );

  /// Short git commit the build was made from, empty when unknown.
  static const gitCommit = String.fromEnvironment(
    'MESHCORE_REPEATER_MANAGER_GIT_COMMIT',
    defaultValue: '',
  );

  /// `1` when the build tree was dirty, `0` or empty otherwise.
  static const gitDirty = String.fromEnvironment(
    'MESHCORE_REPEATER_MANAGER_GIT_DIRTY',
    defaultValue: '',
  );

  /// The label shown in the UI, e.g. at the foot of the Connect step.
  static String get label => describe(version: version);

  /// The label written into the update log: the UI label plus the build
  /// commit when there is one, so test builds are distinguishable.
  static String get logLabel =>
      describe(version: version, commit: gitCommit, dirty: gitDirty == '1');

  /// `MeshCoreRepeaterManager 1.5.2`, plus `(commit abc123, dirty)`
  /// when a commit is known.
  static String describe({
    required String version,
    String commit = '',
    bool dirty = false,
  }) {
    final suffix =
        commit.isEmpty ? '' : ' (commit $commit${dirty ? ', dirty' : ''})';
    return 'MeshCoreRepeaterManager $version$suffix';
  }
}
