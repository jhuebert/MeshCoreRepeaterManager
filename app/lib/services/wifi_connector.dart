import 'dart:io';

import 'package:flutter/services.dart';

/// Outcome of an attempted programmatic join. A denial or missing platform
/// support means the operator must join in system settings; it is never a
/// silent failure of the upload itself.
enum WifiJoinResult { joined, denied, unavailable }

abstract class WifiConnector {
  Future<bool> get supported;
  Future<WifiJoinResult> join(String ssid);

  /// Release a hotspot binding created by [join]. A no-op where the platform
  /// cannot bind the process to the network.
  Future<void> leave();
}

/// The SSID and fixed gateway of the hotspot `start ota` opens when the
/// repeater has no usable station connection.
const wifiHotspotSsid = 'MeshCore-OTA';
const wifiHotspotHost = '192.168.4.1';

/// Always falls back to manual join. Used when the OS offers no supported
/// programmatic path (notably mobile platforms).
class ManualWifiConnector implements WifiConnector {
  const ManualWifiConnector();

  @override
  Future<bool> get supported async => false;

  @override
  Future<WifiJoinResult> join(String ssid) async => WifiJoinResult.unavailable;

  @override
  Future<void> leave() async {}
}

typedef ProcessRunner = Future<ProcessResult> Function(
    String executable, List<String> arguments);

Future<ProcessResult> defaultProcessRunner(
        String executable, List<String> arguments) =>
    Process.run(executable, arguments);

/// Best-effort join through the desktop OS network tooling. The command is
/// deliberately narrow: it only ever connects to a named network and never
/// changes saved network configuration. Where the OS refuses, the caller shows
/// the manual-join screen instead of retrying in a loop.
class PlatformWifiConnector implements WifiConnector {
  PlatformWifiConnector({
    ProcessRunner? runner,
    bool? isLinux,
    bool? isMacOS,
    bool? isWindows,
  })  : runner = runner ?? defaultProcessRunner,
        _isLinux = isLinux ?? Platform.isLinux,
        _isMacOS = isMacOS ?? Platform.isMacOS,
        _isWindows = isWindows ?? Platform.isWindows;

  final ProcessRunner runner;
  final bool _isLinux;
  final bool _isMacOS;
  final bool _isWindows;

  @override
  Future<bool> get supported async => _isLinux || _isMacOS || _isWindows;

  @override
  Future<WifiJoinResult> join(String ssid) async {
    if (ssid.trim().isEmpty) return WifiJoinResult.denied;
    if (!await supported) return WifiJoinResult.unavailable;
    final (executable, arguments) = _command(ssid);
    try {
      final result = await runner(executable, arguments);
      return result.exitCode == 0
          ? WifiJoinResult.joined
          : WifiJoinResult.denied;
    } catch (_) {
      return WifiJoinResult.unavailable;
    }
  }

  @override
  Future<void> leave() async {}

  (String, List<String>) _command(String ssid) {
    if (_isLinux) return ('nmcli', ['device', 'wifi', 'connect', ssid]);
    if (_isMacOS) {
      return ('networksetup', ['-setairportnetwork', 'en0', ssid]);
    }
    return ('netsh', ['wlan', 'connect', 'name="$ssid"']);
  }
}

/// Joins the repeater hotspot through the platform. On Android this is the
/// system network specifier: the OS shows one confirm dialog for the operator
/// and binds this process to the local network for the transfer.
class AndroidWifiConnector implements WifiConnector {
  AndroidWifiConnector({
    MethodChannel? channel,
    bool? isAndroid,
  })  : _channel = channel ?? const MethodChannel(_channelName),
        _isAndroid = isAndroid ?? Platform.isAndroid;

  static const _channelName = 'org.huebert.meshcorepeatermanager/wifi';
  final MethodChannel _channel;
  final bool _isAndroid;

  @override
  Future<bool> get supported async => _isAndroid;

  @override
  Future<WifiJoinResult> join(String ssid) async {
    if (ssid.trim().isEmpty || !_isAndroid) {
      return WifiJoinResult.unavailable;
    }
    try {
      final result =
          await _channel.invokeMethod<String>('join', {'ssid': ssid});
      return switch (result) {
        'joined' => WifiJoinResult.joined,
        'denied' => WifiJoinResult.denied,
        _ => WifiJoinResult.unavailable,
      };
    } on MissingPluginException {
      return WifiJoinResult.unavailable;
    } on PlatformException {
      return WifiJoinResult.denied;
    }
  }

  @override
  Future<void> leave() async {
    if (!_isAndroid) return;
    try {
      await _channel.invokeMethod<void>('leave');
    } on MissingPluginException {
      // Older build with no release hook; the process ends at the next stop.
    } on PlatformException {
      // Best effort.
    }
  }
}

class FakeWifiConnector implements WifiConnector {
  FakeWifiConnector({this.result = WifiJoinResult.joined});

  WifiJoinResult result;
  final List<String> joined = [];
  bool left = false;

  @override
  Future<bool> get supported async => true;

  @override
  Future<WifiJoinResult> join(String ssid) async {
    joined.add(ssid);
    return result;
  }

  @override
  Future<void> leave() async {
    left = true;
  }
}
