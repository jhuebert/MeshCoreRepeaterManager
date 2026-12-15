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
    } else if (frame[0] == cmdSyncNextMessage) {
      link.simulatePush(Uint8List.fromList([respCodeNoMoreMessages]));
    }
  };
  return link;
}

void main() {
  test('connect drains messages queued before the session', () async {
    // Regression: a companion that queued messages while no client was
    // syncing (a MeshChameleon virtual companion held 66) buried the first
    // CLI replies behind them. Adopting a link must drain the backlog
    // before the first exchange, or replies pair with the wrong commands.
    final app = AppState();
    var syncFrames = 0;
    var queued = 3;
    app.tcpLinkFactory = (_, __) {
      final link = FakeDeviceLink();
      link.frameHandler = (frame) {
        if (frame.isEmpty) return;
        if (frame[0] == cmdGetContacts) {
          link.simulatePush(
              Uint8List.fromList([respCodeEndOfContacts, 0, 0, 0, 0]));
        } else if (frame[0] == cmdSyncNextMessage) {
          syncFrames++;
          if (queued > 0) {
            queued--;
            link.simulatePush(
                Uint8List.fromList([respCodeChannelMsgRecvV3, 0]));
          } else {
            link.simulatePush(Uint8List.fromList([respCodeNoMoreMessages]));
          }
        }
      };
      return link;
    };

    await app.connectTcp(host: '127.0.0.1', port: 5000);

    expect(syncFrames, 4); // 3 queued messages + the terminating NoMore
    expect(app.connectionPhase, ConnectionPhase.connected);
  });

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

  test('a transport reconnect drains messages queued while the link was away',
      () async {
    final app = AppState();
    late FakeDeviceLink link;
    var syncs = 0;
    var queued = 0;
    app.tcpLinkFactory = (_, __) {
      link = FakeDeviceLink();
      link.frameHandler = (frame) {
        if (frame.isEmpty) return;
        if (frame[0] == cmdGetContacts) {
          link.simulatePush(
              Uint8List.fromList([respCodeEndOfContacts, 0, 0, 0, 0]));
        } else if (frame[0] == cmdSyncNextMessage) {
          syncs++;
          if (queued > 0) {
            queued--;
            link.simulatePush(
                Uint8List.fromList([respCodeChannelMsgRecvV3, 0]));
          } else {
            link.simulatePush(Uint8List.fromList([respCodeNoMoreMessages]));
          }
        }
      };
      return link;
    };

    await app.connectTcp(host: '127.0.0.1', port: 5000);
    final before = syncs;

    // Messages accumulated while the transport was disconnected. The
    // auto-redial refreshes facts but previously left the queue to bury
    // the next CLI reply.
    queued = 2;
    link.simulateDrop();
    await link.connect();
    for (var i = 0;
        i < 100 && !app.log.any((l) => l.contains('discarded'));
        i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }

    expect(syncs, before + 3);
    expect(app.log.join('\n'), contains('discarded 2 queued companion'));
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
