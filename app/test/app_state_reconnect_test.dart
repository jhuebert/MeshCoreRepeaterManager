import 'dart:typed_data';

import 'package:device_link/device_link.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_protocol/mesh_protocol.dart';

import 'package:meshcore_repeater_manager/app_state.dart';

/// A fake companion that answers the contacts listing with an empty list,
/// like a freshly connected stock companion.
FakeDeviceLink _companion() {
  final link = FakeDeviceLink();
  link.frameHandler = (frame) {
    if (frame.isEmpty) return;
    if (frame[0] == cmdGetContacts) {
      link.simulatePush(
          Uint8List.fromList([respCodeEndOfContacts, 0, 0, 0, 0]));
    }
  };
  return link;
}

void main() {
  test('reconnect disconnects the superseded link', () async {
    final app = AppState();
    final created = <FakeDeviceLink>[];
    app.tcpLinkFactory = (_, __) {
      final link = _companion();
      created.add(link);
      return link;
    };

    await app.connectTcp(host: '127.0.0.1', port: 5000);
    expect(created, hasLength(1));
    expect(created.single.calls, isNot(contains('disconnect')));

    await app.reconnect();

    expect(created, hasLength(2));
    // The adopted-out link must be hung up: a TCP link left running would
    // keep redialing and kick the live connection off the companion.
    expect(created.first.calls, contains('disconnect'));
    expect(app.link, same(created.last));
    expect(app.connectionPhase, ConnectionPhase.connected);
  });

  test('an unexpected drop arms passive reconnect on the link', () async {
    // Regression (Mall Cop, BLE companion): a drop during a radio retune
    // left the adopted link dead forever, because TCP redials itself but
    // BLE never does and nothing armed the OS-level passive reconnect.
    final app = AppState();
    late FakeDeviceLink fake;
    app.tcpLinkFactory = (_, __) => fake = _companion();

    await app.connectTcp(host: '127.0.0.1', port: 5000);
    expect(fake.passiveStarts, 0);

    fake.simulateDrop();
    for (var i = 0; i < 100 && fake.passiveStarts == 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(fake.passiveStarts, 1);
    expect(fake.passiveRequested, isTrue);
    expect(app.log.any((l) => l.contains('companion link lost')), isTrue);

    // The companion returns through the armed passive request, then drops
    // again: each unexpected drop arms once.
    await fake.simulatePassiveConnect();
    fake.simulateDrop();
    for (var i = 0; i < 100 && fake.passiveStarts < 2; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(fake.passiveStarts, 2);
  });

  test('a transport reconnect refreshes the companion facts', () async {
    final app = AppState();
    late FakeDeviceLink fake;
    app.tcpLinkFactory = (_, __) => fake = _companion();

    await app.connectTcp(host: '127.0.0.1', port: 5000);
    expect(app.companionPreset?.frequencyHz, 915000000);

    // The companion's radio preset changed while it was away (e.g. it
    // rebooted onto a different saved preset), then the link dropped and
    // the transport redialed on its own.
    await fake.setRadioParams(const RadioParams(
      frequencyHz: 868000000,
      bandwidthHz: 125000,
      spreadingFactor: 7,
      codingRate: 5,
    ));
    fake.simulateDrop();
    await fake.connect();

    for (var i = 0;
        i < 100 && app.companionPreset?.frequencyHz != 868000000;
        i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(app.companionPreset?.frequencyHz, 868000000);
    expect(app.companionPreset?.bandwidthHz, 125000);
  });
}
