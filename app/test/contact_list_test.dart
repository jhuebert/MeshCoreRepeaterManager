import 'dart:async';
import 'dart:typed_data';

import 'package:device_link/device_link.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_protocol/mesh_protocol.dart';

import 'package:meshcore_repeater_manager/app_state.dart';

import 'support.dart';

Uint8List _startFrame(int total) => Uint8List.fromList([
      respCodeContactsStart,
      total & 0xFF,
      (total >> 8) & 0xFF,
      (total >> 16) & 0xFF,
      (total >> 24) & 0xFF,
    ]);

Uint8List _contactFrame(Contact contact) =>
    Uint8List.fromList([respCodeContact, ...contact.toCompanionFrameBody()]);

Uint8List _endFrame() =>
    Uint8List.fromList([respCodeEndOfContacts, 0, 0, 0, 0]);

void _answerSync(FakeDeviceLink link) {
  link.simulatePush(Uint8List.fromList([respCodeNoMoreMessages]));
}

void main() {
  test('a failed refresh keeps the last contact list', () async {
    final link = FakeDeviceLink();
    var fail = false;
    link.frameHandler = (frame) {
      if (frame.isEmpty) return;
      if (frame[0] == cmdSyncNextMessage) return _answerSync(link);
      if (frame[0] != cmdGetContacts) return;
      if (fail) {
        link.simulatePush(Uint8List.fromList([respCodeErr, errCodeTableFull]));
        return;
      }
      link.simulatePush(_startFrame(1));
      link.simulatePush(_contactFrame(contact('hill', key: keyOf(1))));
      link.simulatePush(_endFrame());
    };
    final app = AppState()..tcpLinkFactory = (_, __) => link;
    await app.connectTcp(host: 'companion', port: 5000);
    expect(app.contacts.map((c) => c.name), ['hill']);
    expect(app.contactsReportedTotal, 1);

    fail = true;
    await app.refreshContacts();
    expect(app.contactsError, isNotNull);
    expect(app.contacts.map((c) => c.name), ['hill']);
    expect(app.contactsReportedTotal, 1);
    expect(app.contactsMissingCount, 0);

    fail = false;
    await app.refreshContacts();
    expect(app.contactsError, isNull);
    expect(app.contacts.map((c) => c.name), ['hill']);
  });

  test(
    'a list that stays short keeps the reported total for the warning',
    () async {
      final link = FakeDeviceLink();
      var fetches = 0;
      link.frameHandler = (frame) {
        if (frame.isEmpty) return;
        if (frame[0] == cmdSyncNextMessage) return _answerSync(link);
        if (frame[0] != cmdGetContacts) return;
        fetches++;
        link.simulatePush(_startFrame(2));
        link.simulatePush(_contactFrame(contact('hill', key: keyOf(1))));
        link.simulatePush(_endFrame());
      };
      final app = AppState()..tcpLinkFactory = (_, __) => link;
      await app.connectTcp(host: 'companion', port: 5000);

      expect(fetches, 2); // initial list plus one retry when it came up short
      expect(app.contacts.map((c) => c.name), ['hill']);
      expect(app.contactsReportedTotal, 2);
      expect(app.contactsMissingCount, 1);
    },
  );

  test('overlapping refresh calls share one contact fetch', () async {
    final link = FakeDeviceLink();
    var hold = false;
    Completer<void>? gate;
    var fetches = 0;
    void pushList() {
      link.simulatePush(_startFrame(1));
      link.simulatePush(_contactFrame(contact('hill', key: keyOf(1))));
      link.simulatePush(_endFrame());
    }

    link.frameHandler = (frame) {
      if (frame.isEmpty) return;
      if (frame[0] == cmdSyncNextMessage) return _answerSync(link);
      if (frame[0] != cmdGetContacts) return;
      fetches++;
      if (hold) {
        final pending = Completer<void>();
        gate = pending;
        pending.future.then((_) => pushList());
        return;
      }
      pushList();
    };
    final app = AppState()..tcpLinkFactory = (_, __) => link;
    await app.connectTcp(host: 'companion', port: 5000);
    expect(fetches, 1);

    hold = true;
    final first = app.refreshContacts();
    await Future<void>.delayed(Duration.zero);
    final second = app.refreshContacts();
    expect(identical(first, second), isTrue);
    expect(fetches, 2);

    gate!.complete();
    await Future.wait([first, second]);
    expect(fetches, 2);
    expect(app.contacts.map((c) => c.name), ['hill']);
  });
}

List<int> keyOf(int seed) =>
    List<int>.generate(32, (i) => (seed * 31 + i) & 0xFF);
