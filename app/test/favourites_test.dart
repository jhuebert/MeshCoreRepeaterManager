import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_protocol/mesh_protocol.dart';

import 'package:meshcore_repeater_manager/app_state.dart';
import 'package:meshcore_repeater_manager/screens/target_screen.dart';

import 'support.dart';

void main() {
  testWidgets('companion-favourited repeaters list first, read-only',
      (tester) async {
    final app = AppState();
    app.contacts = [
      contact('alpha'),
      contact('bravo', key: keyOf(2)),
      contact('charlie', key: keyOf(3), flags: contactFlagFavourite),
      contact('delta', key: keyOf(4), flags: 0x10),
    ];
    await tester.pumpWidget(wrap(app, const TargetScreen()));
    await tester.pump();

    List<String> order() => tester
        .widgetList<ListTile>(find.byType(ListTile))
        .map((t) => (t.title as Text).data!)
        .toList();
    expect(order(), ['charlie', 'alpha', 'bravo', 'delta']);

    expect(
        find.descendant(
            of: find.widgetWithText(ListTile, 'charlie'),
            matching: find.byIcon(Icons.star)),
        findsOneWidget);
    expect(
        find.descendant(
            of: find.widgetWithText(ListTile, 'alpha'),
            matching: find.byIcon(Icons.star)),
        findsNothing);
    expect(find.byIcon(Icons.star_border), findsNothing);
    expect(find.byTooltip('Add to favourites'), findsNothing);
    expect(find.byTooltip('Remove from favourites'), findsNothing);
  });

  test('legacy local favourites are ignored and dropped on the next write',
      () async {
    final support = await Directory.systemTemp.createTemp('favourites');
    addTearDown(() => support.delete(recursive: true));
    final settings = File('${support.path}/ota_settings.json');
    final hill = contact('hill', key: keyOf(7));
    await settings.writeAsString(jsonEncode({
      'offline': true,
      'floodScope': 'sco',
      'favourites': [hill.publicKeyHex.toLowerCase()],
    }));

    final app = AppState()..applicationSupportDirectory = () async => support;
    await app.initServices();
    expect(app.offlineMode, isTrue);
    expect(app.floodScope, 'sco');
    expect(app.isFavourite(hill), isFalse);

    await app.setFloodScope('other');
    final saved = jsonDecode(await settings.readAsString()) as Map;
    expect(saved['offline'], isTrue);
    expect(saved['floodScope'], 'other');
    expect(saved.containsKey('favourites'), isFalse);
  });
}

List<int> keyOf(int seed) =>
    List<int>.generate(32, (i) => (seed * 31 + i) & 0xFF);
