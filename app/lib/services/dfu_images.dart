// Seeded versus plain image choice for BLE DFU.
//
// A seeded nRF52 node runs the `*_repeater_ota` build and reports an OTA
// slot. Installing the plain build over DFU would silently downgrade it out
// of LoRa OTA, so the selection is derived from the slot facts and refuses
// rather than guessing. Plain nodes take the plain `<env>` build.

/// True for a build environment of a seeded nRF52 repeater (LoRa OTA slot).
bool isSeededEnvironment(String env) =>
    env.toLowerCase().endsWith('_repeater_ota');

/// The `*_repeater_ota` environment for [env], or [env] when it already is
/// one. Repeater environments already end in `_repeater`, so the OTA
/// variant only adds `_ota`.
String otaEnvironmentFor(String env) =>
    isSeededEnvironment(env) ? env : '${env}_ota';

/// The plain environment for [env], or [env] when it already is one.
String plainEnvironmentFor(String env) => isSeededEnvironment(env)
    ? env.substring(0, env.length - '_ota'.length)
    : env;

/// Pick the DFU image environment for a node on [detectedEnv].
///
/// [seeded] mirrors the `ota status` slot verdict: true when the node
/// reported an OTA slot. Falls back to [detectedEnv] when the desired
/// variant is not known to the app yet. Throws if a seeded node would
/// otherwise be downgraded to the plain build: DFU never does that
/// silently.
String dfuEnvironmentFor({
  required String detectedEnv,
  required bool seeded,
  required Iterable<String> availableEnvs,
}) {
  final known = availableEnvs.toSet();
  final want = seeded
      ? otaEnvironmentFor(detectedEnv)
      : plainEnvironmentFor(detectedEnv);
  if (known.contains(want)) return want;
  if (known.contains(detectedEnv)) return detectedEnv;
  if (seeded && known.contains(plainEnvironmentFor(detectedEnv))) {
    throw StateError(
      'This repeater is seeded for LoRa OTA, but only the plain image is '
      'available. DFU will not downgrade it.',
    );
  }
  return want;
}
