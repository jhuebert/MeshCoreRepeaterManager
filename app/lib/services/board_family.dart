// Read-only board identification for stock repeaters.
//
// Stock firmware has no OTA capability handshake and no WiFi status CLI. Its
// `board` reply is the manufacturer name, which can be matched against the
// build environments the app already knows from releases and its library.
// Only app-slot `.bin` assets (ESP32 OTA targets) are in that set, so a match
// is the strongest read-only signal available without starting the update
// page. No match means "unknown" and the WiFi option stays hidden.

/// Known environments that are not ESP32 OTA targets. Some catalogs carry
/// experimental images for other families; never infer WiFi support from
/// those.
const _nonEsp32Markers = <String>[
  'nrf',
  'rp2040',
  'stm32',
  'espnow',
  't1000e',
  'rak',
  't114',
];

/// True for a known non-ESP32 build environment. Used to keep the WiFi page
/// path off nRF52/STM32/RP2040 fork nodes, which have an OTA slot but no
/// WiFi radio.
bool isNonEsp32Environment(String environment) {
  final lower = environment.toLowerCase();
  return _nonEsp32Markers.any(lower.contains);
}

String _normalize(String value) =>
    value.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');

/// True for a build environment of an nRF52 repeater. DFU onboarding is
/// scoped to this family; ESP32 already onboards over WiFi OTA.
bool isNrf52Environment(String env) {
  final lower = env.toLowerCase();
  return lower.contains('nrf52') || lower.endsWith('_repeater_ota');
}

/// The known environment matching [boardReply], or null when none matches.
String? esp32EnvironmentForBoard(
    String boardReply, Iterable<String> knownEnvironments) {
  final board = _normalize(boardReply);
  if (board.isEmpty) return null;
  for (final env in knownEnvironments) {
    final lower = env.toLowerCase();
    if (_nonEsp32Markers.any(lower.contains)) continue;
    final normalized = _normalize(env);
    if (normalized.isEmpty) continue;
    if (normalized == board ||
        normalized.contains(board) ||
        board.contains(normalized)) {
      return env;
    }
  }
  return null;
}

/// The known nRF52 environment matching [boardReply], or null when none
/// matches. Plain nRF52 names carry no chip marker, so this skips only
/// known non-nRF52 families and matches the rest the same way ESP32 does.
String? nrf52EnvironmentForBoard(
    String boardReply, Iterable<String> knownEnvironments) {
  const nonNrfMarkers = <String>[
    's3',
    'c3',
    'esp32',
    'espnow',
    'rp2040',
    'stm32',
    'v3'
  ];
  final board = _normalize(boardReply);
  if (board.isEmpty) return null;
  for (final env in knownEnvironments) {
    final lower = env.toLowerCase();
    if (nonNrfMarkers.any(lower.contains)) continue;
    final normalized = _normalize(env);
    if (normalized.isEmpty) continue;
    if (normalized == board ||
        normalized.contains(board) ||
        board.contains(normalized)) {
      return env;
    }
  }
  return null;
}
