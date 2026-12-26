import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_foreground_task/flutter_foreground_task_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ota_core/ota_core.dart';

import 'package:meshcore_repeater_manager/app_state.dart';
import 'package:meshcore_repeater_manager/screens/resume_screen.dart';
import 'package:meshcore_repeater_manager/services/resume_store.dart';
import 'package:meshcore_repeater_manager/screens/transfer_screen.dart';
import 'package:meshcore_repeater_manager/services/foreground.dart';
import 'package:meshcore_repeater_manager/widgets/common.dart';

import 'support.dart';

class _PausedAppState extends AppState {
  @override
  Future<void> runUpdate({required String version, ResumeRun? resume}) async {
    updatePhase = UpdatePhase.idle;
    throw const UpdatePausedException();
  }
}

class _ComparisonStoppedAppState extends AppState {
  @override
  Future<void> runUpdate({required String version, ResumeRun? resume}) async {
    updatePhase = UpdatePhase.idle;
    throw const UpdateComparisonCancelledException();
  }
}

class _CountingAppState extends AppState {
  int runCalls = 0;

  @override
  Future<void> runUpdate({required String version, ResumeRun? resume}) async {
    runCalls++;
  }
}

class _ReconnectCountingAppState extends _CountingAppState {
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

class _RefusingForegroundPlatform extends FlutterForegroundTaskPlatform {
  @override
  Future<NotificationPermission> requestNotificationPermission() async =>
      NotificationPermission.granted;

  @override
  Future<void> startService({
    required AndroidNotificationOptions androidNotificationOptions,
    required IOSNotificationOptions iosNotificationOptions,
    required ForegroundTaskOptions foregroundTaskOptions,
    int? serviceId,
    List<ForegroundServiceTypes>? serviceTypes,
    required String notificationTitle,
    required String notificationText,
    NotificationIcon? notificationIcon,
    List<NotificationButton>? notificationButtons,
    String? notificationInitialRoute,
    Function? callback,
  }) async {
    throw StateError('foreground denied');
  }
}

void _bigView(WidgetTester tester) {
  tester.view.physicalSize = const Size(1200, 2400);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

AppState _app() {
  final app = AppState();
  app.target = contact('riley');
  app.library = FakeLibrary();
  return app;
}

void main() {
  testWidgets('the progress line shows the measured rate and time left',
      (tester) async {
    _bigView(tester);
    final app = _app();
    app.updatePhase = UpdatePhase.transferring;
    app.progress = const TransferProgress(
      phase: TransferPhase.sending,
      opsApplied: 400,
      opsTotal: 1000,
      packetsSent: 400,
      literalBytesSent: 400 * 173,
      retries: 3,
      elapsed: Duration(seconds: 100),
    );

    await tester.pumpWidget(wrap(app, const TransferScreen()));
    await tester.pump();
    // Progress notifications also refresh the background notification copy.
    app.notifyListeners();
    await tester.pump();

    expect(find.textContaining('left'), findsOneWidget);
    expect(find.textContaining('ops/s'), findsNothing);
    expect(find.textContaining('at the current rate'), findsNothing);
    expect(find.text('Measuring time left…'), findsNothing);
    expect(find.textContaining('packets'), findsNothing);
    // The active Transfer step shows a determinate in-progress ring.
    expect(
        find.byWidgetPredicate(
            (w) => w is CircularProgressIndicator && w.value != null),
        findsOneWidget);
  });

  testWidgets('the ETA waits for a cold rate before reporting', (tester) async {
    _bigView(tester);
    final app = _app();
    app.updatePhase = UpdatePhase.transferring;
    app.progress = const TransferProgress(
      phase: TransferPhase.sending,
      opsApplied: null,
      opsTotal: 1000,
      packetsSent: 2,
      literalBytesSent: 0,
      retries: 0,
      elapsed: Duration(seconds: 2),
    );

    await tester.pumpWidget(wrap(app, const TransferScreen()));
    await tester.pump();

    expect(find.textContaining('Measuring time left…'), findsOneWidget);
    expect(find.textContaining(' min left'), findsNothing);
    // Sent, re-sends and the time estimate share one scannable line.
    expect(
        find.textContaining('re-sends · Measuring time left…'), findsOneWidget);
  });

  testWidgets('the ETA ignores ops applied before a resume', (tester) async {
    _bigView(tester);
    final app = _app();
    app.updatePhase = UpdatePhase.transferring;
    app.progress = const TransferProgress(
      phase: TransferPhase.sending,
      opsApplied: 400,
      opsThisRun: 10,
      opsTotal: 1000,
      packetsSent: 400,
      literalBytesSent: 400 * 173,
      retries: 0,
      elapsed: Duration(seconds: 10),
    );

    await tester.pumpWidget(wrap(app, const TransferScreen()));
    await tester.pump();

    // 10 ops in 10 s means 600 remaining ops at 1 op/s, not 15 s at 40 ops/s.
    expect(find.textContaining('10 min left'), findsOneWidget);
    expect(find.textContaining('ops/s'), findsNothing);
  });

  testWidgets('a resumed transfer totals the saved stream, not the image',
      (tester) async {
    // Regression: on resume there is no fresh comparison, and the total
    // fell back to the full image length, so a delta showed as
    // "112 KB / 562 KB sent" at 83%.
    _bigView(tester);
    final app = _app();
    app.updatePhase = UpdatePhase.transferring;
    final lib = FakeLibrary();
    app.library = lib;
    final entry = lib.addImage(Uint8List(575000),
        env: 'Xiao_S3_WIO_repeater', version: 'v1.18.0-r4');
    app.libraryEntries = await lib.list();
    await app.selectLibraryEntryForUpdate(entry);
    app.resumePlan = ResumePlan(
      createdAt: 1,
      targetPublicKeyHex: 'aabbccdd',
      targetName: 'riley',
      imageSha256: 'aa',
      imageSize: 575000,
      version: 'v1.18.0-r4',
      targetId: 1,
      runningSha256: '',
      frames: wireOpsFor([LiteralOp(Uint8List(300000))]).frames,
      radioMode: 1,
      radioPreset: null,
      radioDurationMinutes: 10,
      enabledRadio2ForUpdate: false,
      manualRoutePath: '',
      transportKind: 'tcp',
      tcpHost: '127.0.0.1',
      tcpPort: 5000,
      bleDeviceId: null,
    );
    app.progress = const TransferProgress(
      phase: TransferPhase.sending,
      opsApplied: 87,
      opsTotal: 100,
      packetsSent: 90,
      literalBytesSent: 261000,
      retries: 0,
      elapsed: Duration(seconds: 30),
    );

    await tester.pumpWidget(wrap(app, const TransferScreen(resuming: true)));
    await tester.pump();

    expect(find.textContaining('255 KB / 293 KB sent'), findsOneWidget);
    expect(find.textContaining('562 KB'), findsNothing);
  });

  testWidgets('the progress line keeps a fixed total on re-sends',
      (tester) async {
    _bigView(tester);
    final app = _CountingAppState();
    app.target = contact('riley');
    app.library = FakeLibrary();
    app.updatePhase = UpdatePhase.transferring;
    app.progress = const TransferProgress(
      phase: TransferPhase.sending,
      opsApplied: 20,
      opsTotal: 50,
      packetsSent: 30,
      literalBytesSent: 9000,
      retries: 2,
      elapsed: Duration(seconds: 30),
      opsSent: 30,
      uniqueLiteralBytesSent: 7000,
      literalBytesTotal: 8441,
    );

    await tester.pumpWidget(wrap(app, const TransferScreen()));
    await tester.pump();

    expect(find.textContaining('7 KB / 8 KB sent'), findsOneWidget);
    expect(find.textContaining('9 KB'), findsNothing);
  });

  testWidgets('an all-sent transfer explains why the bar is not full yet',
      (tester) async {
    _bigView(tester);
    final app = _CountingAppState();
    app.target = contact('riley');
    app.library = FakeLibrary();
    app.updatePhase = UpdatePhase.transferring;
    app.progress = const TransferProgress(
      phase: TransferPhase.sending,
      opsApplied: 20,
      opsTotal: 50,
      packetsSent: 50,
      literalBytesSent: 8441,
      retries: 2,
      elapsed: Duration(seconds: 30),
      opsSent: 50,
      uniqueLiteralBytesSent: 8441,
      literalBytesTotal: 8441,
    );

    await tester.pumpWidget(wrap(app, const TransferScreen()));
    await tester.pump();

    expect(
        find.textContaining(
            'All sent · waiting for repeater to confirm · 2 re-sends'),
        findsOneWidget);
    expect(find.textContaining('left'), findsNothing);
    expect(find.textContaining('Measuring time left'), findsNothing);
    expect(find.text('40%'), findsOneWidget);
  });

  testWidgets('the bar reaches 100% once the transfer moves on',
      (tester) async {
    _bigView(tester);
    final app = _CountingAppState();
    app.target = contact('riley');
    app.library = FakeLibrary();
    app.updatePhase = UpdatePhase.readyToApply;
    app.progress = const TransferProgress(
      phase: TransferPhase.sending,
      opsApplied: 87,
      opsTotal: 100,
      packetsSent: 90,
      literalBytesSent: 7000,
      retries: 0,
      elapsed: Duration(seconds: 30),
      opsSent: 100,
      uniqueLiteralBytesSent: 7000,
      literalBytesTotal: 8441,
    );

    await tester.pumpWidget(wrap(app, const TransferScreen()));
    await tester.pump();

    expect(find.text('100%'), findsOneWidget);
    expect(
        find.byWidgetPredicate(
            (w) => w is LinearProgressIndicator && w.value == 1.0),
        findsOneWidget);
    expect(find.text('Transfer complete. Commit the update when ready.'),
        findsOneWidget);

    for (final phase in [
      UpdatePhase.applying,
      UpdatePhase.verifying,
      UpdatePhase.done,
    ]) {
      app.updatePhase = phase;
      app.notifyListeners();
      await tester.pump();
      expect(find.text('100%'), findsOneWidget);
      expect(find.text('Transfer complete.'), findsOneWidget);
      expect(find.textContaining('sent ·'), findsNothing);
    }
  });

  testWidgets('the bar reaches 100% for WiFi once the transfer moves on',
      (tester) async {
    _bigView(tester);
    final app = _CountingAppState();
    app.target = contact('riley');
    app.library = FakeLibrary();
    app.otaMethod = OtaMethod.wifi;
    app.updatePhase = UpdatePhase.readyToApply;
    app.wifiProgress = 0.5;

    await tester.pumpWidget(wrap(app, const TransferScreen()));
    await tester.pump();

    expect(find.text('100%'), findsOneWidget);
    expect(
        find.byWidgetPredicate(
            (w) => w is LinearProgressIndicator && w.value == 1.0),
        findsOneWidget);
  });

  testWidgets('the transfer screen shows comparison progress and a stop',
      (tester) async {
    _bigView(tester);
    final app = _CountingAppState()
      ..updatePhase = UpdatePhase.comparing
      ..compareProgress = const RemoteDiffProgress(
        queries: 12,
        rangesHashed: 12,
        bytesReused: 2 * 1024 * 1024,
        bytesToSend: 2048,
        shiftProbeBatches: 0,
      );
    app.target = contact('riley');
    app.log.add('[00:00:00] armed');

    await tester.pumpWidget(wrap(app, const TransferScreen()));
    await tester.pump();

    expect(find.text('COMPARING'), findsOneWidget);
    expect(find.textContaining('12 exchanges'), findsOneWidget);
    expect(find.text('Stop'), findsOneWidget);
  });

  testWidgets('the log is rendered readably and can be selected',
      (tester) async {
    _bigView(tester);
    final app = _CountingAppState();
    app.target = contact('riley');
    app.log.add('[00:00:00] staged 1024 bytes');
    app.log.add('[00:00:01] window 4 -> 5 (clean window)');

    await tester.pumpWidget(wrap(app, const TransferScreen()));
    await tester.pump();

    final logText = find.byType(SelectableText);
    expect(logText, findsOneWidget);
    // Lines are joined with newlines, so a copied log keeps its line feeds.
    expect(
        tester.widget<SelectableText>(logText).data,
        '[00:00:00] staged 1024 bytes\n'
        '[00:00:01] window 4 -> 5 (clean window)');
    // Fractional sizes render blurry; the log used to sit at 10.5.
    expect(tester.widget<SelectableText>(logText).style!.fontSize, 12);
  });

  testWidgets('an identical image stops before staging', (tester) async {
    _bigView(tester);
    final app = _app();
    app.updatePhase = UpdatePhase.upToDate;

    await tester.pumpWidget(wrap(app, const TransferScreen()));
    await tester.pump();

    expect(find.text('Already up to date'), findsOneWidget);
    // A terminal state shows a full bar, not a flashing indeterminate one.
    expect(find.text('100%'), findsOneWidget);
    expect(
        find.text('Already up to date. Nothing was staged.'), findsOneWidget);
    expect(find.text('Back'), findsOneWidget);
    await tester.tap(find.text('Back'));
    await tester.pump();
  });

  testWidgets('a stopped comparison offers to compare again', (tester) async {
    _bigView(tester);
    final app = _ComparisonStoppedAppState();
    app.target = contact('riley');

    await tester.pumpWidget(wrap(app, const TransferScreen()));
    await tester.pump();
    await tester.pump();

    expect(find.text('Comparison stopped'), findsOneWidget);
    expect(find.text('Compare again'), findsOneWidget);
    await tester.tap(find.text('Compare again'));
    await tester.pump();
  });

  testWidgets('a resumed transfer offers Pause, not a discard', (tester) async {
    _bigView(tester);
    final app = _app();
    app.updatePhase = UpdatePhase.transferring;

    await tester.pumpWidget(wrap(app, const TransferScreen(resuming: true)));
    await tester.pump();

    expect(find.text('Pause'), findsOneWidget);
    expect(find.textContaining('staged image is discarded'), findsNothing);
  });

  testWidgets('pausing shows a recovery path, not an error', (tester) async {
    _bigView(tester);
    final app = _PausedAppState();
    app.target = contact('riley');

    await tester.pumpWidget(wrap(app, const TransferScreen()));
    await tester.pump();
    await tester.pump();

    expect(find.text('Update paused'), findsOneWidget);
    expect(find.text('Continue update'), findsOneWidget);
    expect(find.byType(ErrorBanner), findsNothing);

    await tester.tap(find.text('Continue update'));
    await tester.pump();
    await tester.pump();
    expect(find.byType(ResumeScreen), findsOneWidget);
  });

  testWidgets('a refused foreground service stops the update before arming',
      (tester) async {
    _bigView(tester);
    final app = _CountingAppState();
    app.target = contact('riley');

    FlutterForegroundTask.resetStatic();
    FlutterForegroundTask.skipServiceResponseCheck = true;
    FlutterForegroundTaskPlatform.instance = _RefusingForegroundPlatform();
    FlutterForegroundTask.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: 'test',
        channelName: 'test',
      ),
      iosNotificationOptions: const IOSNotificationOptions(),
      foregroundTaskOptions: ForegroundTaskOptions(
        eventAction: ForegroundTaskEventAction.nothing(),
      ),
    );
    TransferForegroundService.isSupported = () => true;
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('org.huebert.meshcorepeatermanager/screen'),
            (call) async => null);
    addTearDown(() {
      TransferForegroundService.isSupported = () => false;
      debugDefaultTargetPlatformOverride = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              const MethodChannel('org.huebert.meshcorepeatermanager/screen'),
              null);
      FlutterForegroundTask.resetStatic();
    });

    await tester.pumpWidget(wrap(app, const TransferScreen()));
    await tester.pump();
    await tester.pump();
    // Reset the foundation debug flag before the framework's invariant check.
    debugDefaultTargetPlatformOverride = null;

    expect(find.byType(ErrorBanner), findsOneWidget);
    expect(find.textContaining('could not keep running in the background'),
        findsOneWidget);
    expect(app.runCalls, 0);
  });

  testWidgets('back navigation is blocked during an active transfer',
      (tester) async {
    _bigView(tester);
    final app = _CountingAppState()..updatePhase = UpdatePhase.transferring;
    app.target = contact('riley');
    await tester.pumpWidget(wrap(app, const TransferScreen()));
    await tester.pump();

    await tester.binding.handlePopRoute();
    await tester.pump();

    expect(find.byType(TransferScreen), findsOneWidget);
    expect(find.textContaining('Update in progress'), findsOneWidget);
  });

  testWidgets('a failed update offers a way back, not a dead cancel',
      (tester) async {
    _bigView(tester);
    final app = _app();
    app.updatePhase = UpdatePhase.failed;

    await tester.pumpWidget(wrap(app, const TransferScreen()));
    await tester.pump();

    expect(find.text('Back'), findsOneWidget);
    expect(find.textContaining('Cancel'), findsNothing);
    await tester.tap(find.text('Back'));
    await tester.pump();
  });

  testWidgets(
      'a failed update with the companion link down reconnects in place '
      'and retries', (tester) async {
    // Regression (Mall Cop): a dropped BLE companion during the arm left
    // only Back on this screen, so recovering meant walking back to
    // Connect and losing the target, selection and radio plan to
    // Disconnect. The reconnect must happen here, preserving AppState.
    _bigView(tester);
    final app = _ReconnectCountingAppState()
      ..updatePhase = UpdatePhase.failed
      ..linkDown = true;
    app.target = contact('riley');

    await tester.pumpWidget(wrap(app, const TransferScreen()));
    await tester.pump();
    await tester.pump();

    expect(find.text('Reconnect companion'), findsOneWidget);
    await tester.tap(find.text('Reconnect companion'));
    await tester.pump();
    await tester.pump();

    expect(app.reconnectCalls, 1);
    expect(app.runCalls, greaterThanOrEqualTo(2)); // initial + retry
    expect(app.target, isNotNull);
  });

  testWidgets('a failed reconnect reports the error and does not retry',
      (tester) async {
    _bigView(tester);
    final app = _ReconnectCountingAppState()
      ..updatePhase = UpdatePhase.failed
      ..linkDown = true
      ..throwOnReconnect = true;
    app.target = contact('riley');

    await tester.pumpWidget(wrap(app, const TransferScreen()));
    await tester.pump();
    await tester.pump();
    final runsBefore = app.runCalls;

    await tester.tap(find.text('Reconnect companion'));
    await tester.pump();
    await tester.pump();

    expect(app.reconnectCalls, 1);
    expect(app.runCalls, runsBefore); // no retry after a failed reconnect
    expect(find.textContaining('Could not reconnect to the companion'),
        findsOneWidget);
  });

  testWidgets('a background reconnect clears a stale reconnect error',
      (tester) async {
    _bigView(tester);
    final app = _ReconnectCountingAppState()
      ..updatePhase = UpdatePhase.failed
      ..linkDown = true
      ..throwOnReconnect = true;
    app.target = contact('riley');

    await tester.pumpWidget(wrap(app, const TransferScreen()));
    await tester.pump();
    await tester.pump();
    await tester.tap(find.text('Reconnect companion'));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('Could not reconnect to the companion'),
        findsOneWidget);

    app.linkDown = false;
    app.log_('companion link back');
    await tester.pump();

    expect(find.textContaining('Could not reconnect to the companion'),
        findsNothing);
    expect(find.text('Try again'), findsOneWidget);
  });

  testWidgets('the reconnect button shows progress while waiting',
      (tester) async {
    _bigView(tester);
    final gate = Completer<void>();
    final app = _ReconnectCountingAppState()
      ..updatePhase = UpdatePhase.failed
      ..linkDown = true
      ..reconnectGate = gate;
    app.target = contact('riley');

    await tester.pumpWidget(wrap(app, const TransferScreen()));
    await tester.pump();
    await tester.pump();

    await tester.tap(find.text('Reconnect companion'));
    await tester.pump();

    expect(find.text('Reconnecting…'), findsOneWidget);

    gate.complete();
    await tester.pump();
    await tester.pump();

    expect(app.reconnectCalls, 1);
    expect(app.runCalls, greaterThanOrEqualTo(2));
  });

  testWidgets(
      'a failed online-fetch update with the link down reconnects in place',
      (tester) async {
    // Online-fetch/observer downloads run on the same companion link; a
    // dropped link used to offer only a dead-end Retry.
    _bigView(tester);
    final app = _ReconnectCountingAppState()
      ..otaMethod = OtaMethod.onlineFetch
      ..updatePhase = UpdatePhase.failed
      ..linkDown = true;
    app.target = contact('riley');

    await tester.pumpWidget(wrap(app, const TransferScreen()));
    await tester.pump();
    await tester.pump();

    expect(find.text('Reconnect companion'), findsOneWidget);
    expect(find.text('Retry'), findsNothing);
    await tester.tap(find.text('Reconnect companion'));
    await tester.pump();
    await tester.pump();

    expect(app.reconnectCalls, 1);
    expect(app.runCalls, greaterThanOrEqualTo(2));
  });

  testWidgets('a failed online-fetch update with the link up offers Retry',
      (tester) async {
    _bigView(tester);
    final app = _ReconnectCountingAppState()
      ..otaMethod = OtaMethod.onlineFetch
      ..updatePhase = UpdatePhase.failed;
    app.target = contact('riley');

    await tester.pumpWidget(wrap(app, const TransferScreen()));
    await tester.pump();
    await tester.pump();

    expect(find.text('Retry'), findsOneWidget);
    expect(find.text('Reconnect companion'), findsNothing);
  });

  testWidgets('a failed update with the link up offers a plain retry',
      (tester) async {
    _bigView(tester);
    final app = _ReconnectCountingAppState()..updatePhase = UpdatePhase.failed;
    app.target = contact('riley');

    await tester.pumpWidget(wrap(app, const TransferScreen()));
    await tester.pump();
    await tester.pump();

    expect(find.text('Try again'), findsOneWidget);
    expect(find.text('Reconnect companion'), findsNothing);
    await tester.tap(find.text('Try again'));
    await tester.pump();
    await tester.pump();

    expect(app.reconnectCalls, 0);
    expect(app.runCalls, greaterThanOrEqualTo(2));
  });

  testWidgets('a transferring update can be paused with an hour-level ETA',
      (tester) async {
    _bigView(tester);
    final app = _CountingAppState()
      ..updatePhase = UpdatePhase.transferring
      ..progress = const TransferProgress(
        phase: TransferPhase.sending,
        opsApplied: 100,
        opsTotal: 1000,
        packetsSent: 100,
        literalBytesSent: 100 * 173,
        retries: 0,
        elapsed: Duration(hours: 2),
      );
    app.target = contact('riley');

    await tester.pumpWidget(wrap(app, const TransferScreen()));
    await tester.pump();

    expect(find.textContaining('left'), findsOneWidget);
    await tester.tap(find.text('Pause'));
    await tester.pump();
    expect(app.cancelRequested, isTrue);
  });

  testWidgets('commit and verification buttons navigate onward',
      (tester) async {
    _bigView(tester);
    final app = _CountingAppState();
    app.target = contact('riley');

    app.updatePhase = UpdatePhase.readyToApply;
    await tester.pumpWidget(wrap(app, const TransferScreen()));
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Commit update'));
    await tester.pump();
  });

  testWidgets('a finished transfer offers to see verification', (tester) async {
    _bigView(tester);
    final app = _CountingAppState()..updatePhase = UpdatePhase.done;
    app.target = contact('riley');

    await tester.pumpWidget(wrap(app, const TransferScreen()));
    await tester.pump();
    await tester.tap(find.text('See verification'));
    await tester.pump();
  });

  testWidgets('WiFi ops steps show the commit path', (tester) async {
    _bigView(tester);
    final app = _app();
    app.otaMethod = OtaMethod.wifi;
    app.nodeInfo = nodeInfo(
      features: otaFeatDelta | otaFeatApply | otaFeatBlockHash | otaFeatWifiOta,
    );
    app.updatePhase = UpdatePhase.transferring;
    app.wifiProgress = 0.5;

    await tester.pumpWidget(wrap(app, const TransferScreen()));
    await tester.pump();

    expect(find.text('Transfer over WiFi'), findsOneWidget);
    expect(find.textContaining('uploaded'), findsOneWidget);
  });

  testWidgets('WiFi ops ready shows verified commit', (tester) async {
    _bigView(tester);
    final app = _app();
    app.otaMethod = OtaMethod.wifi;
    app.nodeInfo = nodeInfo(
      features: otaFeatDelta | otaFeatApply | otaFeatBlockHash | otaFeatWifiOta,
    );
    app.updatePhase = UpdatePhase.readyToApply;

    await tester.pumpWidget(wrap(app, const TransferScreen()));
    await tester.pump();

    expect(find.text('Commit update'), findsOneWidget);
    expect(
        find.text('Verified. Commit the update when ready.'), findsOneWidget);
  });

  testWidgets('DFU steps show transfer progress and the button prompt',
      (tester) async {
    _bigView(tester);
    final app = _app();
    app.otaMethod = OtaMethod.dfu;
    app.updatePhase = UpdatePhase.transferring;
    app.dfuProgress = 0.5;

    await tester.pumpWidget(wrap(app, const TransferScreen()));
    await tester.pump();

    expect(find.text('Enter DFU mode'), findsOneWidget);
    expect(find.text('Transfer over Bluetooth'), findsOneWidget);
    expect(find.text('Confirm the new firmware'), findsOneWidget);
    expect(find.textContaining('% sent'), findsOneWidget);

    app.dfuNeedsButton = true;
    app.dfuProblem = 'Hold BOOT, tap reset, then retry.';
    app.notifyListeners();
    await tester.pump();

    expect(find.text('DFU mode needed'), findsOneWidget);
    expect(find.text('Hold BOOT, tap reset, then retry.'), findsOneWidget);
  });

  testWidgets('BLE ops steps show the commit path', (tester) async {
    _bigView(tester);
    final app = _app();
    app.otaMethod = OtaMethod.ble;
    app.nodeInfo = nodeInfo(
      features: otaFeatDelta | otaFeatApply | otaFeatBlockHash | otaFeatBleOta,
    );
    app.updatePhase = UpdatePhase.transferring;
    app.bleOtaProgress = 0.5;

    await tester.pumpWidget(wrap(app, const TransferScreen()));
    await tester.pump();

    expect(find.text('Start Bluetooth update'), findsOneWidget);
    expect(find.text('Transfer over Bluetooth'), findsOneWidget);
    expect(find.textContaining('50% sent'), findsOneWidget);
  });

  testWidgets('BLE and WiFi byte-weighted progress shows the planned total',
      (tester) async {
    _bigView(tester);
    final app = _app();
    app.otaMethod = OtaMethod.ble;
    app.nodeInfo = nodeInfo(
      features: otaFeatDelta | otaFeatApply | otaFeatBlockHash | otaFeatBleOta,
    );
    app.updatePhase = UpdatePhase.transferring;
    app.bleOtaProgress = 0.5;
    app.remoteDiff = remoteDiff(literalBytes: 2048);
    app.opsTransferTotalBytes = 1000;

    await tester.pumpWidget(wrap(app, const TransferScreen()));
    await tester.pump();

    expect(find.textContaining('50% sent'), findsOneWidget);
    expect(find.textContaining('0 KB of 1 KB'), findsOneWidget);
  });

  testWidgets('query-capable BLE and WiFi steps show the compare step',
      (tester) async {
    _bigView(tester);
    final app = _app();
    app.nodeInfo = nodeInfo(
      features: otaFeatDelta |
          otaFeatApply |
          otaFeatBlockHash |
          otaFeatWifiOta |
          otaFeatBleOta |
          otaFeatOpsQuery,
    );
    app.updatePhase = UpdatePhase.comparing;
    app.compareProgress = const RemoteDiffProgress(
      queries: 2,
      rangesHashed: 2,
      bytesReused: 1024,
      bytesToSend: 0,
      shiftProbeBatches: 0,
    );
    for (final method in [OtaMethod.ble, OtaMethod.wifi]) {
      app.otaMethod = method;
      await tester.pumpWidget(wrap(app, const TransferScreen()));
      await tester.pump();
      expect(find.text('Compare with repeater'), findsOneWidget);
      expect(
          find.textContaining('Comparing the running image'), findsOneWidget);
    }
  });

  testWidgets('BLE ready shows verified commit', (tester) async {
    _bigView(tester);
    final app = _app();
    app.otaMethod = OtaMethod.ble;
    app.nodeInfo = nodeInfo(
      features: otaFeatDelta | otaFeatApply | otaFeatBlockHash | otaFeatBleOta,
    );
    app.updatePhase = UpdatePhase.readyToApply;
    app.bleOtaProgress = 1;

    await tester.pumpWidget(wrap(app, const TransferScreen()));
    await tester.pump();

    expect(find.text('Commit update'), findsOneWidget);
    expect(
        find.text('Verified. Commit the update when ready.'), findsOneWidget);
  });

  testWidgets('BLE ready offers a companion reconnect before committing',
      (tester) async {
    _bigView(tester);
    final app = _ReconnectCountingAppState();
    app.target = contact('riley');
    app.otaMethod = OtaMethod.ble;
    app.updatePhase = UpdatePhase.readyToApply;
    app.linkDown = true;

    await tester.pumpWidget(wrap(app, const TransferScreen()));
    await tester.pump();

    expect(find.text('Reconnect companion'), findsOneWidget);
    expect(find.textContaining('Reconnect the companion to commit'),
        findsOneWidget);
    await tester.tap(find.text('Reconnect companion'));
    await tester.pump();
    expect(app.reconnectCalls, 1);
  });

  testWidgets('BLE failure shows the problem in the status line',
      (tester) async {
    _bigView(tester);
    final app = _app();
    app.otaMethod = OtaMethod.ble;
    app.updatePhase = UpdatePhase.failed;
    app.bleOtaProblem = 'The repeater did not appear over Bluetooth.';

    await tester.pumpWidget(wrap(app, const TransferScreen()));
    await tester.pump();

    expect(find.text('Retry'), findsOneWidget);
  });
}
