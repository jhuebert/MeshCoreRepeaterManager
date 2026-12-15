import 'dart:typed_data';

import 'package:device_link/device_link.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_protocol/mesh_protocol.dart';

import 'package:meshcore_repeater_manager/app_state.dart';
import 'package:meshcore_repeater_manager/services/radio_plan.dart';

import 'support.dart';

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

class _LoggingLink extends FakeDeviceLink {
  _LoggingLink(this.events, this.label);

  final List<String> events;
  final String label;

  @override
  Future<void> connect() async {
    await super.connect();
    events.add('connect:$label');
  }

  @override
  Future<void> disconnect() async {
    events.add('disconnect:$label');
    await super.disconnect();
  }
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

  test('reconnect releases the superseded link before opening the new one',
      () async {
    // Regression (BLE reconnect): both BLE links wrap the same
    // BluetoothDevice, whose disconnect is device-wide. Disconnecting the
    // superseded link after the new one connected tore the fresh GATT
    // connection back down.
    final app = AppState();
    final events = <String>[];
    var created = 0;
    app.tcpLinkFactory = (_, __) {
      final index = created++;
      events.add('create:$index');
      final link = _LoggingLink(events, 'link$index');
      link.frameHandler = (frame) {
        if (frame.isEmpty) return;
        if (frame[0] == cmdGetContacts) {
          link.simulatePush(
              Uint8List.fromList([respCodeEndOfContacts, 0, 0, 0, 0]));
        }
      };
      return link;
    };

    await app.connectTcp(host: '127.0.0.1', port: 5000);
    events.clear();

    final first = app.reconnect();
    final second = app.reconnect();
    expect(identical(first, second), isTrue,
        reason: 'overlapping reconnects share one attempt');
    await first;

    expect(created, 2);
    expect(events, ['disconnect:link0', 'create:1', 'connect:link1']);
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

  test('a failed reconnect keeps the workflow and stays in the down state',
      () async {
    final app = AppState();
    app.tcpLinkFactory = (_, __) => _companion();
    await app.connectTcp(host: '127.0.0.1', port: 5000);
    app.selectTarget(contact('riley'));
    app.otaMethod = OtaMethod.onlineFetch;

    app.tcpLinkFactory = (_, __) => throw StateError('no companion');
    await expectLater(app.reconnect(), throwsA(isA<StateError>()));

    expect(app.linkDown, isTrue);
    expect(app.target?.name, 'riley');
    expect(app.otaMethod, OtaMethod.onlineFetch);
    expect(app.connectionPhase, ConnectionPhase.connected);

    // A later reconnect is not stuck behind the failed attempt.
    app.tcpLinkFactory = (_, __) => _companion();
    await app.reconnect();
    expect(app.linkDown, isFalse);
    expect(app.link, isNotNull);
  });

  test('reconnect after a drop preserves the workflow state', () async {
    // Regression (Mall Cop): recovering a dropped BLE companion meant
    // backing out to Connect and reconnecting through Disconnect, which
    // discards the target, probe facts, method, radio plan and manual
    // route. reconnect() adopts over the old link without disposing, so
    // all of it must survive.
    final app = AppState();
    final created = <FakeDeviceLink>[];
    app.tcpLinkFactory = (_, __) {
      final link = _companion();
      created.add(link);
      return link;
    };

    await app.connectTcp(host: '127.0.0.1', port: 5000);
    app.selectTarget(contact('riley'));
    app.nodeInfo = nodeInfo();
    app.radioPlan = const RadioPlan(
      mode: RadioMode.tempRadio,
      preset: LoRaPreset(
        frequencyHz: 926000000,
        bandwidthHz: 500000,
        spreadingFactor: 7,
        codingRate: 5,
      ),
    );
    app.manualRoutePath = 'c0ff';
    app.otaMethod = OtaMethod.onlineFetch;

    created.single.simulateDrop();
    for (var i = 0; i < 100 && !app.linkDown; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(app.linkDown, isTrue);

    await app.reconnect();

    expect(created, hasLength(2));
    expect(app.linkDown, isFalse);
    expect(app.target?.name, 'riley');
    expect(app.nodeInfo, isNotNull);
    expect(app.radioPlan.mode, RadioMode.tempRadio);
    expect(app.radioPlan.preset?.frequencyHz, 926000000);
    expect(app.manualRoutePath, 'c0ff');
    expect(app.otaMethod, OtaMethod.onlineFetch);
  });
}
