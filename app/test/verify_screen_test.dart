import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ota_core/ota_core.dart' show ApplyOutcome;
import 'package:meshcore_repeater_manager/app_state.dart';
import 'package:meshcore_repeater_manager/screens/verify_screen.dart';

import 'support.dart';

/// The verify step must never claim success unless the node reported the image
/// that was sent, and a rollback is a rollback — not a verified update.
class _VerifyingApp extends AppState {
  @override
  Future<void> applyAndVerify({required String expectedVersion}) async {
    // Keep the phase under test stable: no flow is wired to apply against.
  }
}

class _ReconnectAppState extends AppState {
  int reconnectCalls = 0;
  bool throwOnReconnect = false;
  Completer<void>? reconnectGate;

  @override
  Future<void> reconnect() async {
    reconnectCalls++;
    final gate = reconnectGate;
    if (gate != null) await gate.future;
    if (throwOnReconnect) throw StateError('no companion');
    linkDown = false;
    notifyListeners();
  }
}

class _ApplyCountingApp extends AppState {
  int applyCalls = 0;

  @override
  Future<void> applyAndVerify({required String expectedVersion}) async {
    applyCalls++;
  }
}

void main() {
  /// Pump the verify screen in [phase]. No flow is wired, so the screen's
  /// automatic apply fails immediately and leaves the phase exactly as set.
  Future<void> pumpVerify(WidgetTester tester, AppState app) async {
    tester.view.physicalSize = const Size(1200, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(wrap(app, const VerifyScreen()));
    await tester.pump();
  }

  testWidgets('a verified image is reported as verified', (tester) async {
    final app = AppState()
      ..updatePhase = UpdatePhase.done
      ..verifyMatched = true
      ..rolledBack = false;
    await pumpVerify(tester, app);

    expect(find.text('Update verified'), findsOneWidget);
    expect(find.text('Rolled back to the previous firmware'), findsNothing);
  });

  testWidgets('a BLE staged update applies through the companion path',
      (tester) async {
    final app = _ApplyCountingApp()
      ..otaMethod = OtaMethod.ble
      ..updatePhase = UpdatePhase.readyToApply;
    await pumpVerify(tester, app);
    await tester.pump();

    expect(app.applyCalls, 1);
  });

  testWidgets('a rollback is never shown as a verified update', (tester) async {
    final app = AppState()
      ..updatePhase = UpdatePhase.done
      ..verifyMatched = true // the node answered — but on the old image
      ..rolledBack = true;
    await pumpVerify(tester, app);

    expect(find.text('Rolled back to the previous firmware'), findsOneWidget);
    expect(find.text('Update verified'), findsNothing);
    expect(find.textContaining('image matches the one that was sent'),
        findsNothing);
  });

  testWidgets('a staged but uncommitted update offers an apply retry',
      (tester) async {
    final app = AppState()
      ..updatePhase = UpdatePhase.failed
      ..verifyMatched = false
      ..applyOutcome = ApplyOutcome.stagedNotApplied;
    await pumpVerify(tester, app);

    expect(find.text('Update not committed'), findsOneWidget);
    expect(find.text('Try again'), findsOneWidget);
    expect(find.textContaining('still holding the verified image'),
        findsOneWidget);
  });

  testWidgets('rollback is unavailable while the reboot is still deciding',
      (tester) async {
    final app = AppState()..updatePhase = UpdatePhase.verifying;
    await pumpVerify(tester, app);

    final button = tester.widget<OutlinedButton>(
      find.widgetWithText(OutlinedButton, 'Roll back'),
    );
    expect(button.onPressed, isNull);
  });

  testWidgets('back navigation is blocked while apply/verify is deciding',
      (tester) async {
    final app = _VerifyingApp()..updatePhase = UpdatePhase.verifying;
    await pumpVerify(tester, app);

    await tester.binding.handlePopRoute();
    await tester.pump();

    expect(find.byType(VerifyScreen), findsOneWidget);
    expect(find.textContaining('Verification in progress'), findsOneWidget);
  });

  testWidgets('a dropped companion link can be reconnected on Verify',
      (tester) async {
    // Regression: link drops during apply/verification were swallowed as
    // "still booting" for up to five minutes with no way to recover.
    final app = _ReconnectAppState()
      ..updatePhase = UpdatePhase.verifying
      ..linkDown = true;
    await pumpVerify(tester, app);

    expect(find.textContaining('The companion link dropped'), findsOneWidget);
    expect(find.text('Reconnect companion'), findsOneWidget);

    await tester.tap(find.text('Reconnect companion'));
    await tester.pump();
    await tester.pump();

    expect(app.reconnectCalls, 1);
    expect(find.text('Reconnect companion'), findsNothing);
  });

  testWidgets('a failed reconnect on Verify explains itself and stays put',
      (tester) async {
    final app = _ReconnectAppState()
      ..updatePhase = UpdatePhase.verifying
      ..linkDown = true
      ..throwOnReconnect = true;
    await pumpVerify(tester, app);

    await tester.tap(find.text('Reconnect companion'));
    await tester.pump();
    await tester.pump();

    expect(app.reconnectCalls, 1);
    expect(find.textContaining('Could not reconnect to the companion'),
        findsOneWidget);
    expect(find.text('Reconnect companion'), findsOneWidget);
  });

  testWidgets('the Verify reconnect button shows progress while waiting',
      (tester) async {
    final gate = Completer<void>();
    final app = _ReconnectAppState()
      ..updatePhase = UpdatePhase.verifying
      ..linkDown = true
      ..reconnectGate = gate;
    await pumpVerify(tester, app);

    await tester.tap(find.text('Reconnect companion'));
    await tester.pump();
    expect(find.text('Reconnecting…'), findsOneWidget);

    gate.complete();
    await tester.pump();
    await tester.pump();
    expect(app.reconnectCalls, 1);
    expect(find.text('Reconnecting…'), findsNothing);
  });

  testWidgets('a WiFi upload does not run a second apply', (tester) async {
    final app = AppState()
      ..otaMethod = OtaMethod.wifi
      ..updatePhase = UpdatePhase.done
      ..verifyMatched = true;
    await pumpVerify(tester, app);

    expect(find.text('Update verified'), findsOneWidget);
    expect(find.text('Roll back'), findsNothing);
    expect(find.textContaining('Node is rebooting'), findsNothing);
  });

  testWidgets('a version-only result is not called a hash match',
      (tester) async {
    final app = AppState()
      ..otaMethod = OtaMethod.wifi
      ..updatePhase = UpdatePhase.done
      ..verifyMatched = true
      ..verificationLevel = VerificationLevel.versionOnly;
    await pumpVerify(tester, app);

    expect(find.text('Firmware updated'), findsOneWidget);
    expect(find.text('Update verified'), findsNothing);
    expect(find.textContaining('version match only'), findsOneWidget);
  });

  testWidgets('a plain DFU result hides rollback and skips the apply',
      (tester) async {
    final app = AppState()
      ..otaMethod = OtaMethod.dfu
      ..updatePhase = UpdatePhase.done
      ..verifyMatched = true
      ..verificationLevel = VerificationLevel.versionOnly;
    await pumpVerify(tester, app);

    expect(find.text('Firmware updated'), findsOneWidget);
    expect(find.text('Roll back'), findsNothing);
    expect(find.textContaining('Node is rebooting'), findsNothing);
  });

  testWidgets('a seeded DFU keeps rollback after landing on an ota build',
      (tester) async {
    final app = AppState()
      ..otaMethod = OtaMethod.dfu
      ..nodeInfo = nodeInfo()
      ..updatePhase = UpdatePhase.done
      ..verifyMatched = true;
    await pumpVerify(tester, app);

    expect(find.text('Update verified'), findsOneWidget);
    expect(find.text('Roll back'), findsOneWidget);
  });
}
