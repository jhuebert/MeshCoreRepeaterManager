import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:meshcore_repeater_manager/app_state.dart';
import 'package:meshcore_repeater_manager/screens/radio_settings_screen.dart';
import 'package:meshcore_repeater_manager/services/firmware_library.dart';
import 'package:meshcore_repeater_manager/services/radio_plan.dart';
import 'package:meshcore_repeater_manager/services/wifi_status.dart';
import 'package:ota_core/ota_core.dart';

import 'support.dart';

const _live = LoRaPreset(
  frequencyHz: 910525000,
  bandwidthHz: 62500,
  spreadingFactor: 7,
  codingRate: 5,
);

AppState _app({RadioMode mode = RadioMode.tempRadio, bool? radio2}) {
  final app = AppState();
  app.target = contact('riley');
  app.nodePreset = _live;
  app.radio2Enabled = radio2;
  app.radioPlan = RadioPlan(
    mode: mode,
    preset: RadioPlan.suggestTempRadio(_live),
  );
  return app;
}

void _bigView(WidgetTester tester) {
  tester.view.physicalSize = const Size(1200, 2400);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

void main() {
  testWidgets('offers the three radios and explains the private preset',
      (tester) async {
    _bigView(tester);
    final app = _app();
    await tester.pumpWidget(wrap(app, const RadioSettingsScreen()));
    await tester.pump();

    expect(find.text('Live mesh'), findsOneWidget);
    expect(find.text('Temporary private channel'), findsOneWidget);
    expect(find.text('The repeater\'s second preset'), findsOneWidget);
    expect(find.text('PRIVATE PRESET'), findsOneWidget);
    expect(find.textContaining('renews it automatically'), findsOneWidget);
    expect(find.text('Step 5 of 8'), findsOneWidget);
  });

  testWidgets('the private channel renews itself; no duration input',
      (tester) async {
    _bigView(tester);
    final app = _app();
    await tester.pumpWidget(wrap(app, const RadioSettingsScreen()));
    await tester.pump();

    expect(
        find.textContaining('${RadioPlan.tempRadioChunkMinutes}-minute chunks'),
        findsOneWidget);
    expect(find.textContaining('renews it automatically'), findsOneWidget);
    expect(find.widgetWithText(TextField, 'Keep the preset for (minutes)'),
        findsNothing);
  });

  testWidgets('an invalid preset is refused before continuing', (tester) async {
    _bigView(tester);
    final app = _app();
    await tester.pumpWidget(wrap(app, const RadioSettingsScreen()));
    await tester.pump();

    await tester.enterText(
        find.widgetWithText(TextField, 'Frequency (MHz)'), '100');
    await tester.pump();

    expect(
        find.textContaining('frequency must be 150 to 2500'), findsOneWidget);
    final save = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, 'Review'),
    );
    expect(save.onPressed, isNull);
  });

  testWidgets('the private preset starts from the repeater settings',
      (tester) async {
    _bigView(tester);
    final app = _app();
    await tester.pumpWidget(wrap(app, const RadioSettingsScreen()));
    await tester.pump();

    // No region-specific "suggest" button: the fields are prefilled from the
    // node's own preset and stay editable for other regions.
    expect(find.text('Suggest settings'), findsNothing);
    expect(find.textContaining('Started from the repeater'), findsOneWidget);
    final field = tester.widget<TextField>(
      find.widgetWithText(TextField, 'Frequency (MHz)'),
    );
    expect(field.controller!.text, isNotEmpty);
    final save = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, 'Review'),
    );
    expect(save.onPressed, isNotNull);
  });

  testWidgets(
      'switching from live mesh seeds a private preset clear of the live band',
      (tester) async {
    _bigView(tester);
    final app = _app(mode: RadioMode.liveMesh);
    app.radioPlan = const RadioPlan(mode: RadioMode.liveMesh);
    await tester.pumpWidget(wrap(app, const RadioSettingsScreen()));
    await tester.pump();

    await tester.tap(find.text('Temporary private channel'));
    await tester.pump();
    final field = tester.widget<TextField>(
      find.widgetWithText(TextField, 'Frequency (MHz)'),
    );
    final expected = RadioPlan.suggestTempRadio(_live);
    expect(field.controller!.text, isNot('${_live.frequencyMhz}'));
    expect(field.controller!.text, contains('${expected.frequencyMhz}'));
    expect(find.textContaining('must not overlap'), findsNothing);

    final review = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, 'Review'),
    );
    expect(review.onPressed, isNotNull);
  });

  testWidgets('switching from live mesh to radio2 avoids the overlap error',
      (tester) async {
    _bigView(tester);
    final app = _app(mode: RadioMode.liveMesh, radio2: false);
    app.radioPlan = const RadioPlan(mode: RadioMode.liveMesh);
    await tester.pumpWidget(wrap(app, const RadioSettingsScreen()));
    await tester.pump();

    await tester.tap(find.text('The repeater\'s second preset'));
    await tester.pump();

    expect(
        find.textContaining('must not overlap the live preset'), findsNothing);
    final review = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, 'Review'),
    );
    expect(review.onPressed, isNotNull);
  });

  testWidgets('starting points fill the preset and keep the frequency',
      (tester) async {
    _bigView(tester);
    final app = _app();
    await tester.pumpWidget(wrap(app, const RadioSettingsScreen()));
    await tester.pump();

    expect(find.text('Fast'), findsOneWidget);
    expect(find.text('Balanced'), findsOneWidget);
    expect(find.text('Long range'), findsOneWidget);
    expect(find.textContaining('Starting points only.'), findsOneWidget);
    final field = tester.widget<TextField>(
      find.widgetWithText(TextField, 'Frequency (MHz)'),
    );
    final frequency = field.controller!.text;

    await tester.tap(find.text('Fast'));
    await tester.pump();
    expect(find.textContaining('125 kHz · SF7 · CR4/5'), findsOneWidget);

    await tester.tap(find.text('Balanced'));
    await tester.pump();
    expect(find.textContaining('125 kHz · SF8 · CR4/5'), findsOneWidget);

    await tester.tap(find.text('Long range'));
    await tester.pump();
    expect(find.textContaining('$frequency MHz · 62.5 kHz · SF7 · CR4/5'),
        findsOneWidget);
    expect(field.controller!.text, frequency);

    await tester.tap(find.text('Review'));
    await tester.pumpAndSettle();
    expect(app.radioPlan.preset!.bandwidthHz, _live.bandwidthHz);
    expect(app.radioPlan.preset!.spreadingFactor, _live.spreadingFactor);
    expect(app.radioPlan.preset!.codingRate, _live.codingRate);
    expect(app.radioPlan.preset!.frequencyHz,
        RadioPlan.suggestTempRadio(_live).frequencyHz);
  });

  testWidgets('one starting point is selected when it matches the live preset',
      (tester) async {
    _bigView(tester);
    const liveFast = LoRaPreset(
      frequencyHz: 910525000,
      bandwidthHz: 125000,
      spreadingFactor: 7,
      codingRate: 5,
    );
    final app = _app();
    app.nodePreset = liveFast;
    app.radioPlan = RadioPlan(
      mode: RadioMode.tempRadio,
      preset: RadioPlan.suggestTempRadio(liveFast),
    );
    await tester.pumpWidget(wrap(app, const RadioSettingsScreen()));
    await tester.pump();

    // The fields match both Fast and the live preset, but the control is
    // single-selection: only Long range, the live-derived default, is shown
    // selected, and pumping must not assert.
    final segmented = tester.widget<SegmentedButton>(
      find.byWidgetPredicate((widget) => widget is SegmentedButton),
    );
    expect(segmented.selected, hasLength(1));
    expect(segmented.selected.single.toString(), contains('longRange'));

    await tester.tap(find.text('Balanced'));
    await tester.pump();
    expect(find.textContaining('125 kHz · SF8 · CR4/5'), findsOneWidget);
  });

  testWidgets('starting point labels fit on one line at phone width',
      (tester) async {
    // At a phone-sized width the selected segment's check icon squeezes
    // "Long range" onto two lines; the control hides the icon so every
    // label stays on one line. (The test font is wider than Roboto, so
    // 600dp here pressures the layout like ~360dp on a device.)
    tester.view.physicalSize = const Size(600, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final app = _app();
    await tester.pumpWidget(wrap(app, const RadioSettingsScreen()));
    await tester.pump();

    expect(tester.getSize(find.text('Long range')).height, lessThan(30));
  });

  testWidgets('continuing stores the preset, then moves on', (tester) async {
    _bigView(tester);
    final app = _app();
    await tester.pumpWidget(wrap(app, const RadioSettingsScreen()));
    await tester.pump();

    await tester.enterText(
        find.widgetWithText(TextField, 'Frequency (MHz)'), '914');
    await tester.pump();
    await tester.tap(find.text('Review'));
    await tester.pumpAndSettle();

    expect(app.radioPlan.mode, RadioMode.tempRadio);
    expect(app.radioPlan.preset!.frequencyMhz, 914);
    // The next wizard step is the review summary.
    expect(find.text('Step 6 of 8'), findsOneWidget);
  });

  testWidgets('switching to live mesh hides the preset and shows the path',
      (tester) async {
    _bigView(tester);
    final app = _app();
    await tester.pumpWidget(wrap(app, const RadioSettingsScreen()));
    await tester.pump();

    await tester.tap(find.text('Live mesh'));
    await tester.pump();

    expect(find.text('PRIVATE PRESET'), findsNothing);
    expect(find.text('Direct path override (optional)'), findsOneWidget);
    await tester.tap(find.text('Review'));
    await tester.pumpAndSettle();
    expect(app.radioPlan.mode, RadioMode.liveMesh);
  });

  testWidgets('no transfer time is guessed before the comparison',
      (tester) async {
    _bigView(tester);
    final app = _app();
    final lib = FakeLibrary();
    app.library = lib;
    final entry = lib.addImage(Uint8List.fromList(List.filled(120000, 3)),
        env: 'Xiao_S3_WIO_repeater_observer', version: 'v1.1.0-rc5');
    app.libraryEntries = await lib.list();
    await app.selectLibraryEntryForUpdate(entry);

    await tester.pumpWidget(wrap(app, const RadioSettingsScreen()));
    await tester.pump();

    expect(find.textContaining('Estimated transfer:'), findsNothing);
    expect(find.textContaining('airtime'), findsNothing);
  });

  testWidgets('the direct path override accepts and rejects paths',
      (tester) async {
    _bigView(tester);
    final app = _app(mode: RadioMode.liveMesh);
    await tester.pumpWidget(wrap(app, const RadioSettingsScreen()));
    await tester.pump();

    expect(find.text('Step 5 of 8'), findsOneWidget);
    expect(find.text('Direct path override (optional)'), findsOneWidget);
    await tester.enterText(
        find.widgetWithText(TextField, 'Direct path override (optional)'),
        'c0ff');
    await tester.pump();
    expect(app.manualRoutePath, 'c0ff');

    await tester.enterText(
        find.widgetWithText(TextField, 'Direct path override (optional)'),
        'not-hex');
    await tester.pumpAndSettle();
    expect(app.manualRouteError, isNotNull);
    final save = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, 'Review'),
    );
    expect(save.onPressed, isNull);
    expect(find.text('Fix the direct path override above.'), findsOneWidget);
  });

  testWidgets('an existing radio2 configuration is called out', (tester) async {
    _bigView(tester);
    final app = _app(mode: RadioMode.radio2, radio2: true);
    await tester.pumpWidget(wrap(app, const RadioSettingsScreen()));
    await tester.pump();

    expect(find.textContaining('radio2 is already enabled'), findsOneWidget);
    expect(find.textContaining('will not change the node'), findsOneWidget);
  });

  testWidgets('radio2 must clear the live band', (tester) async {
    _bigView(tester);
    final app = _app(mode: RadioMode.radio2, radio2: false);
    await tester.pumpWidget(wrap(app, const RadioSettingsScreen()));
    await tester.pump();

    // Same frequency as the live preset: refused.
    await tester.enterText(
        find.widgetWithText(TextField, 'Frequency (MHz)'), '910.525');
    await tester.pump();

    expect(find.textContaining('must not overlap'), findsOneWidget);
    final save = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, 'Review'),
    );
    expect(save.onPressed, isNull);
  });

  testWidgets('an existing radio2 preset is used without editing',
      (tester) async {
    _bigView(tester);
    final app = _app(mode: RadioMode.radio2, radio2: true);
    app.radio2Preset = _live.copyWith(frequencyHz: 914000000);
    await tester.pumpWidget(wrap(app, const RadioSettingsScreen()));
    await tester.pump();

    expect(find.textContaining('Using the repeater\'s current radio2 preset'),
        findsOneWidget);
    expect(find.text('Fast'), findsNothing);
    expect(find.widgetWithText(TextField, 'Frequency (MHz)'), findsNothing);
    await tester.tap(find.text('Review'));
    await tester.pumpAndSettle();
    expect(app.radioPlan.preset!.frequencyMhz, 914);
  });

  testWidgets('tempradio warns that radio2 is paused during the transfer',
      (tester) async {
    _bigView(tester);
    final app = _app(mode: RadioMode.tempRadio, radio2: true);
    await tester.pumpWidget(wrap(app, const RadioSettingsScreen()));
    await tester.pump();

    expect(
        find.textContaining(
            'radio2 is paused while the private channel is in use'),
        findsOneWidget);
  });

  testWidgets('WiFi options stay hidden on an unsupported repeater',
      (tester) async {
    _bigView(tester);
    final app = _app();
    await tester.pumpWidget(wrap(app, const RadioSettingsScreen()));
    await tester.pump();

    expect(find.textContaining('Over WiFi'), findsNothing);
    expect(find.text('Download on the repeater'), findsNothing);
    expect(find.text('Over the mesh'), findsOneWidget);
  });

  testWidgets('a stock repeater offers only its WiFi page', (tester) async {
    _bigView(tester);
    final app = _app();
    app.wifiOnlyMode = true;
    app.stockBoardEnvironment = 'Xiao_S3_WIO_repeater_observer';
    await tester.pumpWidget(wrap(app, const RadioSettingsScreen()));
    await tester.pump();

    expect(find.text('Over the mesh'), findsNothing);
    expect(find.text('Over WiFi, repeater hotspot'), findsOneWidget);
    expect(find.text('Download on the repeater'), findsNothing);
    await tester.tap(find.text('Review'));
    await tester.pumpAndSettle();
    expect(app.otaMethod, OtaMethod.wifi);
  });

  testWidgets('a non-ESP32 fork repeater hides the WiFi paths', (tester) async {
    _bigView(tester);
    final app = _app();
    const env = 't1000e_repeater_ota';
    app.catalog = catalog([
      release('v1.19.0', images: [asset(env, 'v1.19.0')]),
    ]);
    app.nodeInfo = nodeInfo(
        targetId: targetIdForEnvironment(env),
        slotSize: 393216,
        features: otaFeatDelta | otaFeatApply | otaFeatBlockHash);
    await tester.pumpWidget(wrap(app, const RadioSettingsScreen()));
    await tester.pump();

    expect(find.textContaining('Over WiFi'), findsNothing);
    expect(find.text('Download on the repeater'), findsNothing);
    expect(find.text('Over the mesh'), findsOneWidget);
  });

  testWidgets('an observer sees one WiFi path and the online option',
      (tester) async {
    _bigView(tester);
    final app = _app();
    app.nodeInfo = nodeInfo(
        features: otaFeatDelta |
            otaFeatApply |
            otaFeatBlockHash |
            otaFeatOnlineFetch);
    app.wifiLink = WifiLinkState.disconnected;
    await tester.pumpWidget(wrap(app, const RadioSettingsScreen()));
    await tester.pump();

    expect(find.text('Over WiFi, repeater hotspot'), findsOneWidget);
    expect(find.text('Download on the repeater'), findsOneWidget);
    await tester.tap(find.text('Download on the repeater'));
    await tester.tap(find.text('Review'));
    await tester.pumpAndSettle();
    expect(app.otaMethod, OtaMethod.onlineFetch);
  });

  testWidgets('a manually imported image hides the online option',
      (tester) async {
    _bigView(tester);
    final app = _app();
    app.nodeInfo = nodeInfo(
        features: otaFeatDelta |
            otaFeatApply |
            otaFeatBlockHash |
            otaFeatOnlineFetch);
    app.selectedLibraryEntry = LibraryEntry(
      id: 'import',
      fileName: 'custom.bin',
      env: 'xiao_s3_wio',
      version: 'v1.0.0',
      origin: 'import',
      size: 64,
      sha256: '00' * 32,
      added: DateTime(2026, 1, 1),
    );
    // A stale online-fetch choice from a prior selection must fall back too.
    app.otaMethod = OtaMethod.onlineFetch;
    await tester.pumpWidget(wrap(app, const RadioSettingsScreen()));
    await tester.pump();

    expect(find.text('Download on the repeater'), findsNothing);
    // The WiFi path is still offered; only the repeater-download path needs
    // a published release.
    expect(find.textContaining('Over WiFi'), findsOneWidget);
  });

  testWidgets('a connected observer offers the LAN path instead of hotspot',
      (tester) async {
    _bigView(tester);
    final app = _app();
    app.nodeInfo = nodeInfo(
        features: otaFeatDelta |
            otaFeatApply |
            otaFeatBlockHash |
            otaFeatOnlineFetch);
    app.wifiLink = WifiLinkState.connected;
    await tester.pumpWidget(wrap(app, const RadioSettingsScreen()));
    await tester.pump();

    expect(find.text('Over WiFi, your network'), findsOneWidget);
    expect(find.text('Over WiFi, repeater hotspot'), findsNothing);
  });

  testWidgets('a WiFi choice bypasses an invalid radio plan', (tester) async {
    _bigView(tester);
    final app = _app(mode: RadioMode.radio2);
    app.radioPlan = RadioPlan(mode: RadioMode.radio2, preset: _live);
    app.nodeInfo = nodeInfo();
    await tester.pumpWidget(wrap(app, const RadioSettingsScreen()));
    await tester.pump();

    expect(find.widgetWithText(FilledButton, 'Review'), findsOneWidget);
    await tester.tap(find.text('Over WiFi, repeater hotspot'));
    await tester.pump();
    final review = tester
        .widget<FilledButton>(find.widgetWithText(FilledButton, 'Review'));
    expect(review.onPressed, isNotNull);
  });

  testWidgets('an nRF52 repeater sees the Bluetooth DFU option',
      (tester) async {
    _bigView(tester);
    final app = _app();
    app.catalog = catalog([
      release('v1.19.0', images: [asset('rak4631_repeater_ota', 'v1.19.0')]),
    ]);
    app.nodeInfo =
        nodeInfo(targetId: targetIdForEnvironment('rak4631_repeater_ota'));
    await tester.pumpWidget(wrap(app, const RadioSettingsScreen()));
    await tester.pump();

    expect(find.text('Over Bluetooth DFU'), findsOneWidget);
    expect(find.textContaining('nRF52 only'), findsOneWidget);
    await tester.tap(find.text('Over Bluetooth DFU'));
    await tester.pump();
    expect(find.textContaining('The radio plan below does not apply'),
        findsOneWidget);
    await tester.tap(find.text('Review'));
    await tester.pumpAndSettle();
    expect(app.otaMethod, OtaMethod.dfu);
  });

  testWidgets('a BLE OTA repeater offers Over Bluetooth and selects it',
      (tester) async {
    _bigView(tester);
    final app = _app();
    app.nodeInfo = nodeInfo(
        features:
            otaFeatDelta | otaFeatApply | otaFeatBlockHash | otaFeatBleOta);
    await tester.pumpWidget(wrap(app, const RadioSettingsScreen()));
    await tester.pump();

    expect(find.text('Over Bluetooth'), findsOneWidget);
    expect(find.textContaining('nRF52 and ESP32 update-enabled builds'),
        findsOneWidget);
    await tester.tap(find.text('Over Bluetooth'));
    await tester.pump();
    expect(find.text('Frequency (MHz)'), findsNothing);
    expect(
        find.textContaining(
            'This device connects directly to the repeater over Bluetooth'),
        findsOneWidget);
    await tester.tap(find.text('Review'));
    await tester.pumpAndSettle();
    expect(app.otaMethod, OtaMethod.ble);
  });

  testWidgets('Over Bluetooth stays hidden without the feature or platform',
      (tester) async {
    _bigView(tester);
    final app = _app();
    await tester.pumpWidget(wrap(app, const RadioSettingsScreen()));
    await tester.pump();
    expect(find.text('Over Bluetooth'), findsNothing);

    app.nodeInfo = nodeInfo(
        features:
            otaFeatDelta | otaFeatApply | otaFeatBlockHash | otaFeatBleOta);
    app.bleOtaPlatformSupported = false;
    await tester.pumpWidget(wrap(app, const RadioSettingsScreen()));
    await tester.pump();
    expect(find.text('Over Bluetooth'), findsNothing);
  });

  testWidgets('a stale BLE method falls back when no longer supported',
      (tester) async {
    _bigView(tester);
    final app = _app()..otaMethod = OtaMethod.ble;
    await tester.pumpWidget(wrap(app, const RadioSettingsScreen()));
    await tester.pump();
    expect(find.text('Over the mesh'), findsOneWidget);
    await tester.tap(find.text('Review'));
    await tester.pumpAndSettle();
    expect(app.otaMethod, OtaMethod.lora);
  });
}
