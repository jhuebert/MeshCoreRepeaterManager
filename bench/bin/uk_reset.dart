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
  final contacts = await client.listContacts();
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

Future<void> rebootNode(CompanionClient client, Contact t, String name) async {
  stdout.writeln('rebooting $name via remote CLI...');
  try {
    await client.remoteCli(t, 'reboot');
  } catch (_) {
    // expected: node dies mid-command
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

Future<void> main(List<String> argv) async {
  final skipXiao = argv.contains('--skip-xiao');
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
  link = back;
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
    await link.setContactPath(xiao,
        path: Uint8List.fromList([0xfd]), // T1000 pubkey first byte
        encodedPathLen: PathUtils.encodePathLen(1, 1));
    stdout.writeln('Xiao path set via T1000');
  }

  // 2) reboot both repeaters (relay first, then target)
  for (final prefix in ['fdc32839', '3d3bc06e']) {
    if (skipXiao && prefix == '3d3bc06e') continue;
    final t = await resolve(client, prefix);
    await rebootNode(client, t, prefix);
  }

  // 3) clock sync + verify
  final epoch = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  for (final prefix in ['fdc32839', '3d3bc06e']) {
    if (skipXiao && prefix == '3d3bc06e') continue;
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
