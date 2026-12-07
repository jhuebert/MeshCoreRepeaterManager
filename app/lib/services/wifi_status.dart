/// Read-only WiFi facts from an observer repeater's admin CLI.
///
/// `get wifi.status` is answered only by observer builds:
/// `wifi connected ip:192.0.2.10 rssi:-58`, or
/// `wifi disconnected ip:0.0.0.0 rssi:0`. `get mqtt.status` carries the same
/// fact as `wifi:up` / `wifi:down`. Nothing here starts WiFi or opens a page.
enum WifiLinkState { connected, disconnected, unknown }

WifiLinkState parseWifiStatus(String? reply) {
  if (reply == null || reply.trim().isEmpty) return WifiLinkState.unknown;
  final lower = reply.toLowerCase();
  if (lower.contains('disconnected') || lower.contains('wifi:down')) {
    return WifiLinkState.disconnected;
  }
  if (lower.contains('connected') || lower.contains('wifi:up')) {
    return WifiLinkState.connected;
  }
  return WifiLinkState.unknown;
}

/// The stored network name, or null when none is configured. The password is
/// never read by the app.
String? parseWifiSsid(String? reply) {
  if (reply == null) return null;
  var value = reply.trim();
  // CLI replies may keep the prompt prefix (`> FA5` / `> (not set)`).
  if (value.startsWith('>')) value = value.substring(1).trim();
  final lower = value.toLowerCase();
  if (value.isEmpty || lower == 'not set' || lower == '(not set)') return null;
  return value;
}
