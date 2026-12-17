// Reset bench duty buckets: reboot companion + both repeaters, sync clocks,
// verify radio/dutycycle prefs survived. Temporary bench tool.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:companion_client/companion_client.dart';
import 'package:device_link/device_link.dart';
import 'package:mesh_protocol/mesh_protocol.dart';

Future<TcpDeviceLink> connectLink() async {
  final link = TcpDeviceLink(host: '192.168.1.165', port: 5000);
  await link.connect();
  return link;
}

Future<Contact> resolve(CompanionClient client, String prefix) async {
  await client.drainMessages();
  final contacts = (await client.listContacts()).contacts;
  for (final c in contacts) {
    if (c.publicKeyHex.toLowerCase().startsWith(prefix)) return c;
  }
  throw StateError('contact $prefix missing');
}

Future<bool> tryLogin(CompanionClient client, Contact t) async {
  try {
    final r = await client.login(t, 'password');
    return r.ok && r.isAdmin;
  } catch (_) {
    return false;
  }
}

/// Sync a node's clock over its USB serial CLI. The t1000e RTC resets to
/// a 2024 epoch on reboot, and admin logins are then rejected until the
/// clock is set — and the remote `time` command itself needs a login, so
/// serial is the only way in. Best effort: any failure is logged and the
/// login poll decides.
Future<void> serialSyncClock(String port) async {
  final epoch = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  const script = '''
import serial, time, sys
s = serial.Serial(sys.argv[1], 115200, timeout=0.5)
time.sleep(0.5)
s.write(('time ' + sys.argv[2] + '\\r\\n').encode())
time.sleep(0.3)
end = time.time() + 4
data = b''
while time.time() < end:
    c = s.read(4096)
    if c:
        data += c
s.close()
print(data.decode('utf-8', 'replace'))
''';
  try {
    final r = await Process.run('/home/jason/.platformio/penv/bin/python',
        ['-c', script, port, '$epoch']);
    stdout.writeln('serial clock sync: ${r.stdout.toString().trim()}');
  } catch (e) {
    stdout.writeln('serial clock sync failed: $e');
  }
}

Future<void> rebootNode(CompanionClient client, Contact t, String name) async {
  stdout.writeln('rebooting $name via remote CLI...');
  try {
    // The node reboots inside the command and may never reply; remoteCli
    // has no internal timeout, so bound it here.
    await client
        .remoteCli(t, 'reboot')
        .timeout(const Duration(seconds: 20), onTimeout: () => '');
  } catch (_) {
    // expected: node dies mid-command
  }
  if (name == 'fdc32839') {
    // Let it boot, then fix the RTC over serial before polling login.
    await Future<void>.delayed(const Duration(seconds: 15));
    await serialSyncClock('/dev/ttyACM0');
  }
  final deadline = DateTime.now().add(const Duration(seconds: 180));
  while (DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(seconds: 5));
    if (await tryLogin(client, t)) {
      stdout.writeln('$name back and logged in');
      break;
    }
  }
}

/// Sync the companion clock via CMD_SET_DEVICE_TIME. The companion RTC
/// reverts by roughly a day on reboot (measured 88,765 s behind system
/// time), and repeater admin logins carry companion timestamps the node
/// then rejects as stale - every login after a companion reboot fails
/// until this runs. Raw socket: device_link has no time helper, and the
/// companion accepts one TCP client, so this must run while no
/// TcpDeviceLink session is open.
Future<void> syncCompanionClock() async {
  Socket? sock;
  StreamSubscription<Uint8List>? sub;
  try {
    sock = await Socket.connect('192.168.1.165', 5000)
        .timeout(const Duration(seconds: 10));
    final buf = <int>[];
    sub = sock.listen(buf.addAll, onError: (_) {});
    List<int>? takeFrame() {
      final at = buf.indexOf(0x3E);
      if (at < 0 || buf.length < at + 3) return null;
      final len = buf[at + 1] | (buf[at + 2] << 8);
      if (buf.length < at + 3 + len) return null;
      final payload = buf.sublist(at + 3, at + 3 + len);
      buf.removeRange(0, at + 3 + len);
      return payload;
    }

    Future<List<int>?> nextFrame() async {
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (DateTime.now().isBefore(deadline)) {
        final f = takeFrame();
        if (f != null) return f;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      return takeFrame();
    }

    void send(List<int> payload) {
      sock!.add([
        0x3C,
        payload.length & 0xFF,
        (payload.length >> 8) & 0xFF,
        ...payload
      ]);
    }

    send([5]); // CMD_GET_DEVICE_TIME
    final r = await nextFrame();
    if (r == null || r.length < 5 || r[0] != 9) {
      stdout.writeln('companion clock: no readable reply');
      return;
    }
    final epoch = r[1] | (r[2] << 8) | (r[3] << 16) | (r[4] << 24);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    stdout.writeln(
        'companion clock: $epoch (system $now, offset ${now - epoch}s)');
    if ((now - epoch).abs() <= 120) return;
    send([
      6,
      now & 0xFF,
      (now >> 8) & 0xFF,
      (now >> 16) & 0xFF,
      (now >> 24) & 0xFF
    ]); // CMD_SET_DEVICE_TIME
    await nextFrame();
    stdout.writeln('companion clock set to system time');
  } catch (e) {
    stdout.writeln('companion clock sync failed: $e');
  } finally {
    await sub?.cancel();
    await sock?.close();
  }
}

Future<void> main(List<String> argv) async {
  final skipXiao = argv.contains('--skip-xiao');
  final skipT1000 = argv.contains('--skip-t1000');
  // 1) companion reboot
  var link = await connectLink();
  try {
    await link.reboot();
    stdout.writeln('companion reboot sent');
  } catch (e) {
    stdout.writeln('companion reboot reply: $e (drop expected)');
  }
  try {
    await link.disconnect();
  } catch (_) {}
  // wait for TCP to return
  final deadline = DateTime.now().add(const Duration(seconds: 90));
  TcpDeviceLink? back;
  while (back == null && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(seconds: 3));
    try {
      back = await connectLink();
      final p = await back.radioParams();
      stdout.writeln(
          'companion back: ${p.frequencyHz / 1e6}MHz BW${p.bandwidthHz} SF${p.spreadingFactor} CR${p.codingRate}');
    } catch (_) {
      back = null;
    }
  }
  if (back == null) throw StateError('companion did not return');
  // Clock-sync over a raw socket while no TcpDeviceLink session is open
  // (the companion accepts one TCP client), then reconnect for the rest.
  // The companion needs a moment to drop the old session before it will
  // accept the raw one; retry the sync a few times.
  await back.disconnect();
  await Future<void>.delayed(const Duration(seconds: 3));
  for (var attempt = 0; attempt < 3; attempt++) {
    await syncCompanionClock();
    await Future<void>.delayed(const Duration(seconds: 3));
  }
  link = await connectLink();
  final client = CompanionClient(link);
  final tuning = await link.tuningParams();
  stdout.writeln('companion tuning airtimeFactorMs=${tuning.airtimeFactorMs} '
      'duty=${(1.0 / (1.0 + tuning.airtimeFactorMs / 1000.0) * 100).toStringAsFixed(1)}%');
  // 1b) reset stored paths so logins do not strand behind a dead relay:
  // T1000 zero-hop, Xiao via T1000 (its soak route).
  final t1000 = await resolve(client, 'fdc32839');
  await link.setContactPath(t1000, path: Uint8List(0), encodedPathLen: 0);
  stdout.writeln('T1000 path set zero-hop');
  if (!skipXiao) {
    final xiao = await resolve(client, '3d3bc06e');
    if (skipT1000) {
      // No relay available: reach the Xiao zero-hop so its reboot/login
      // below does not strand behind a dead T1000.
      await link.setContactPath(xiao, path: Uint8List(0), encodedPathLen: 0);
      stdout.writeln('Xiao path set zero-hop (no relay)');
    } else {
      await link.setContactPath(xiao,
          path: Uint8List.fromList([0xfd]), // T1000 pubkey first byte
          encodedPathLen: PathUtils.encodePathLen(1, 1));
      stdout.writeln('Xiao path set via T1000');
    }
  }

  // 2) reboot both repeaters (relay first, then target)
  for (final prefix in ['fdc32839', '3d3bc06e']) {
    if (skipXiao && prefix == '3d3bc06e') continue;
    if (skipT1000 && prefix == 'fdc32839') continue;
    final t = await resolve(client, prefix);
    await rebootNode(client, t, prefix);
  }

  // 3) clock sync + verify
  final epoch = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  for (final prefix in ['fdc32839', '3d3bc06e']) {
    if (skipXiao && prefix == '3d3bc06e') continue;
    if (skipT1000 && prefix == 'fdc32839') continue;
    final t = await resolve(client, prefix);
    var loggedIn = false;
    for (var i = 0; i < 6 && !loggedIn; i++) {
      loggedIn = await tryLogin(client, t);
      if (!loggedIn) {
        await Future<void>.delayed(const Duration(seconds: 5));
      }
    }
    if (!loggedIn) {
      stdout.writeln('$prefix login failed at verify stage');
      continue;
    }
    Future<String> cli(String c) async => (await client.remoteCli(t, c)).trim();
    stdout.writeln('$prefix time sync: ${await cli('time $epoch')}');
    stdout.writeln('$prefix ver: ${await cli('ver')}');
    stdout.writeln('$prefix radio: ${await cli('get radio')}');
    stdout.writeln('$prefix dutycycle: ${await cli('get dutycycle')}');
    stdout.writeln('$prefix repeat: ${await cli('get repeat')}');
    stdout.writeln('$prefix ota: ${await cli('ota status')}');
  }
  await link.disconnect();
  stdout.writeln('RESET DONE');
  exit(0);
}
