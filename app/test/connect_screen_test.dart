import 'dart:async';
import 'dart:typed_data';

import 'package:device_link/device_link.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_protocol/mesh_protocol.dart';

import 'package:meshcore_repeater_manager/app_state.dart';
import 'package:meshcore_repeater_manager/build_info.dart';
import 'package:meshcore_repeater_manager/screens/connect_screen.dart';

import 'support.dart';

class _ReconnectCountingAppState extends AppState {
  int reconnectCalls = 0;
  bool throwOnReconnect = false;
  Completer<void>? reconnectGate;

  @override
  Future<void> reconnect() async {
    reconnectCalls++;
    final gate = reconnectGate;
    if (gate != null) await gate.future;
    if (throwOnReconnect) throw StateError('no companion');
  }
}

void _bigView(WidgetTester tester) {
  tester.view.physicalSize = const Size(1200, 2400);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

void main() {
  testWidgets(
      'tapping Connect with a working companion moves straight to the '
      'repeater step', (tester) async {
    _bigView(tester);
    final app = AppState();
    app.tcpLinkFactory = (_, __) {
      final link = FakeDeviceLink();
      // Answer CMD_GET_CONTACTS with an empty list, like a fresh companion.
      link.frameHandler = (frame) {
        if (frame.isEmpty) return;
        if (frame[0] == cmdGetContacts) {
          link.simulatePush(
              Uint8List.fromList([respCodeEndOfContacts, 0, 0, 0, 0]));
        } else if (frame[0] == cmdSyncNextMessage) {
          // A real companion answers every sync with a message or NoMore;
          // connecting drains the pre-session queue first.
          link.simulatePush(Uint8List.fromList([respCodeNoMoreMessages]));
        }
      };
      return link;
    };

    await tester.pumpWidget(wrap(app, const ConnectScreen()));
    await tester.pump();
    await tester.tap(find.text('Connect'));
    // The companion's push frames flow through the real event loop; let it
    // run, not the fake-async one.
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await tester.pumpAndSettle();

    expect(app.connectionPhase, ConnectionPhase.connected);
    // No second tap needed to reach the repeater list.
    expect(find.text('Pick a repeater'), findsOneWidget);
  });

  testWidgets('a failed connect stays put and shows the error', (tester) async {
    _bigView(tester);
    final app = AppState();
    app.tcpLinkFactory = (_, __) => FakeDeviceLink(connectFailures: 1);

    await tester.pumpWidget(wrap(app, const ConnectScreen()));
    await tester.pump();
    await tester.tap(find.text('Connect'));
    await tester.pumpAndSettle();

    expect(app.connectionPhase, ConnectionPhase.disconnected);
    expect(app.connectError, isNotNull);
    expect(find.text('Pick a repeater'), findsNothing);
    // The form is still there to retry.
    expect(find.text('Connect'), findsOneWidget);
  });

  testWidgets('a failed connect explains it in plain language', (tester) async {
    _bigView(tester);
    final app = AppState();
    app.tcpLinkFactory = (_, __) => FakeDeviceLink(connectFailures: 1);

    await tester.pumpWidget(wrap(app, const ConnectScreen()));
    await tester.pump();
    await tester.tap(find.text('Connect'));
    await tester.pumpAndSettle();

    expect(
        find.text('No companion found there. Check the host and port, then '
            'try again.'),
        findsOneWidget);
    expect(find.textContaining('SocketException'), findsNothing);
  });

  testWidgets('the Connect button shows progress while connecting',
      (tester) async {
    _bigView(tester);
    final app = AppState()..connectionPhase = ConnectionPhase.connecting;

    await tester.pumpWidget(wrap(app, const ConnectScreen()));
    await tester.pump();

    expect(find.text('Connecting…'), findsOneWidget);
    final button = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, 'Connecting…'),
    );
    expect(button.onPressed, isNull);
  });

  testWidgets('a contact fetch in progress is visible', (tester) async {
    _bigView(tester);
    final app = AppState()
      ..connectionPhase = ConnectionPhase.connecting
      ..contactsLoading = true;

    await tester.pumpWidget(wrap(app, const ConnectScreen()));
    await tester.pump();

    expect(find.text('Loading contacts from the companion…'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsWidgets);
  });

  testWidgets('desktop can switch from the TCP default to Bluetooth',
      (tester) async {
    _bigView(tester);
    final app = AppState();

    await tester.pumpWidget(wrap(app, const ConnectScreen()));
    await tester.pump();

    // TCP is the default off mobile, but the BLE option stays available on
    // the platforms where flutter_blue_plus has an implementation.
    expect(find.text('TCP companion'), findsOneWidget);
    await tester.tap(find.text('Bluetooth'));
    await tester.pump();

    expect(find.text('Pair with the companion'), findsOneWidget);
    expect(find.text('TCP companion'), findsNothing);
  });

  testWidgets('a connected user has exactly one forward action',
      (tester) async {
    _bigView(tester);
    final app = AppState();
    app.connectionPhase = ConnectionPhase.connected;
    app.companionName = 'Fake companion';

    await tester.pumpWidget(wrap(app, const ConnectScreen()));
    await tester.pump();

    expect(find.textContaining('Continue'), findsOneWidget);
    expect(find.text('Connect'), findsNothing); // form hidden when connected
    expect(find.widgetWithText(TextButton, 'Disconnect'), findsOneWidget);

    await tester.tap(find.textContaining('Continue'));
    await tester.pumpAndSettle();
    expect(find.text('Pick a repeater'), findsOneWidget);
  });

  testWidgets('the app version is shown at the foot of the Connect step',
      (tester) async {
    _bigView(tester);
    final app = AppState();

    await tester.pumpWidget(wrap(app, const ConnectScreen()));
    await tester.pump();

    expect(find.text(BuildInfo.label), findsOneWidget);
  });

  testWidgets(
      'a dropped companion link offers reconnect instead of only '
      'Disconnect', (tester) async {
    // Regression (Mall Cop): with the link down the connected card still
    // presented Disconnect, the one button that discards the target,
    // selection and radio plan. Reconnecting in place keeps them.
    _bigView(tester);
    final app = _ReconnectCountingAppState()
      ..connectionPhase = ConnectionPhase.connected
      ..companionName = 'Fake companion'
      ..linkDown = true;

    await tester.pumpWidget(wrap(app, const ConnectScreen()));
    await tester.pump();

    expect(find.textContaining('The companion link dropped'), findsOneWidget);
    expect(find.text('Reconnect companion'), findsOneWidget);
    expect(find.widgetWithText(TextButton, 'Disconnect'), findsOneWidget);

    await tester.tap(find.text('Reconnect companion'));
    await tester.pump();

    expect(app.reconnectCalls, 1);
  });

  testWidgets('a failed reconnect on the Connect step explains itself',
      (tester) async {
    _bigView(tester);
    final app = _ReconnectCountingAppState()
      ..connectionPhase = ConnectionPhase.connected
      ..companionName = 'Fake companion'
      ..linkDown = true
      ..throwOnReconnect = true;

    await tester.pumpWidget(wrap(app, const ConnectScreen()));
    await tester.pump();

    await tester.tap(find.text('Reconnect companion'));
    await tester.pump();
    await tester.pump();

    expect(app.reconnectCalls, 1);
    expect(
        find.textContaining('Could not reconnect to the companion. '
            'Check it is powered and nearby'),
        findsOneWidget);
  });

  testWidgets('a background reconnect clears the old reconnect error',
      (tester) async {
    _bigView(tester);
    final app = _ReconnectCountingAppState()
      ..connectionPhase = ConnectionPhase.connected
      ..companionName = 'Fake companion'
      ..linkDown = true
      ..throwOnReconnect = true;

    await tester.pumpWidget(wrap(app, const ConnectScreen()));
    await tester.pump();
    await tester.tap(find.text('Reconnect companion'));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('Could not reconnect to the companion'),
        findsOneWidget);

    // The passive reconnect restored the link on its own.
    app.linkDown = false;
    app.log_('companion link back');
    await tester.pump();

    expect(find.textContaining('Could not reconnect to the companion'),
        findsNothing);
    expect(find.textContaining('Continue'), findsOneWidget);
  });

  testWidgets('the Connect reconnect button shows progress while waiting',
      (tester) async {
    _bigView(tester);
    final gate = Completer<void>();
    final app = _ReconnectCountingAppState()
      ..connectionPhase = ConnectionPhase.connected
      ..companionName = 'Fake companion'
      ..linkDown = true
      ..reconnectGate = gate;

    await tester.pumpWidget(wrap(app, const ConnectScreen()));
    await tester.pump();

    await tester.tap(find.text('Reconnect companion'));
    await tester.pump();

    expect(find.text('Reconnecting…'), findsOneWidget);

    gate.complete();
    await tester.pump();
    await tester.pump();

    expect(app.reconnectCalls, 1);
    expect(find.text('Reconnecting…'), findsNothing);
  });
}
