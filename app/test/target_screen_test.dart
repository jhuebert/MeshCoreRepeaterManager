import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_protocol/mesh_protocol.dart';

import 'package:meshcore_repeater_manager/app_state.dart';
import 'package:meshcore_repeater_manager/screens/target_screen.dart';

import 'support.dart';

void main() {
  testWidgets('repeaters and the manual key are separate tabs', (tester) async {
    final app = AppState();
    app.contacts = [
      contact('riley'),
      contact('harper', key: keyOf(2)),
      contact('chatty companion', advType: advTypeChat, key: keyOf(3)),
    ];

    await tester.pumpWidget(wrap(app, const TargetScreen()));
    await tester.pump();

    expect(find.text('Repeaters'), findsOneWidget);
    expect(find.text('Public key'), findsOneWidget);
    expect(find.text('riley'), findsOneWidget);
    expect(find.text('harper'), findsOneWidget);
    expect(find.text('chatty companion'), findsNothing);

    // Nothing selected: the next step is locked with an explanation.
    final next = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, 'Sign in'),
    );
    expect(next.onPressed, isNull);
    expect(find.textContaining('Choose a repeater'), findsOneWidget);
  });

  testWidgets('the step bar sits in the app bar above the tabs',
      (tester) async {
    final app = AppState();
    await tester.pumpWidget(wrap(app, const TargetScreen()));
    await tester.pump();

    final wizard = find.text('Step 2 of 8');
    expect(wizard, findsOneWidget);
    expect(find.ancestor(of: wizard, matching: find.byType(AppBar)),
        findsOneWidget);
    expect(tester.getRect(wizard).bottom,
        lessThan(tester.getRect(find.text('Repeaters')).top));
  });

  testWidgets('loading the companion contacts shows progress', (tester) async {
    final app = AppState()..contactsLoading = true;
    await tester.pumpWidget(wrap(app, const TargetScreen()));
    await tester.pump();

    expect(find.text('Loading contacts from the companion…'), findsOneWidget);
    expect(find.textContaining('No repeater contacts'), findsNothing);
  });

  testWidgets('a failed contact load offers a reload', (tester) async {
    final app = AppState()
      ..contactsError = 'Could not load contacts from the companion.';
    await tester.pumpWidget(wrap(app, const TargetScreen()));
    await tester.pump();

    expect(find.text('Could not load contacts from the companion.'),
        findsOneWidget);
    expect(find.text('Reload contacts'), findsOneWidget);

    await tester.tap(find.text('Reload contacts'));
    await tester.pump();
    expect(app.contactsLoading, isFalse);
    expect(app.contactsError, isNull);
  });

  testWidgets('an empty list offers a reload', (tester) async {
    final app = AppState()..contacts = const [];
    await tester.pumpWidget(wrap(app, const TargetScreen()));
    await tester.pump();

    expect(find.text('Reload contacts'), findsOneWidget);
    await tester.tap(find.text('Reload contacts'));
    await tester.pump();
    expect(app.contactsLoading, isFalse);
  });

  testWidgets('selecting a repeater unlocks the next step', (tester) async {
    final app = AppState();
    app.contacts = [contact('riley')];
    await tester.pumpWidget(wrap(app, const TargetScreen()));
    await tester.pump();

    await tester.tap(find.text('riley'));
    await tester.pump();

    expect(app.target?.name, 'riley');
    final next = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, 'Sign in'),
    );
    expect(next.onPressed, isNotNull);
  });

  testWidgets('the manual tab accepts a 64-hex public key', (tester) async {
    final app = AppState();
    app.contacts = const [];

    await tester.pumpWidget(wrap(app, const TargetScreen()));
    await tester.pump();
    await tester.tap(find.text('Public key'));
    await tester.pumpAndSettle();

    final key = 'ab' * 32;
    await tester.enterText(find.byType(TextField), key);
    await tester.pump();

    // Too short until 64 characters.
    final short = tester.widget<OutlinedButton>(
      find.widgetWithText(OutlinedButton, 'Use this node'),
    );
    expect(short.onPressed, isNotNull); // 64 chars already entered

    await tester.tap(find.widgetWithText(OutlinedButton, 'Use this node'));
    await tester.pump();

    expect(app.target, isNotNull);
    expect(app.target!.publicKeyHex, key);
  });

  testWidgets('a short manual key cannot be used', (tester) async {
    final app = AppState();
    app.contacts = const [];
    await tester.pumpWidget(wrap(app, const TargetScreen()));
    await tester.pump();
    await tester.tap(find.text('Public key'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), 'abcd');
    await tester.pump();

    final button = tester.widget<OutlinedButton>(
      find.widgetWithText(OutlinedButton, 'Use this node'),
    );
    expect(button.onPressed, isNull);
  });

  testWidgets('non-repeater contacts are never shown', (tester) async {
    final app = AppState();
    app.contacts = [
      contact('riley'),
      contact('chatty companion', advType: advTypeChat, key: keyOf(3)),
    ];
    await tester.pumpWidget(wrap(app, const TargetScreen()));
    await tester.pump();

    expect(find.text('chatty companion'), findsNothing);
    expect(find.text('Show all contacts'), findsNothing);
    expect(find.text('Show repeaters only'), findsNothing);
  });

  testWidgets('search filters repeaters by name and public key and clears',
      (tester) async {
    final app = AppState();
    app.contacts = [
      contact('riley'),
      contact('harper', key: keyOf(2)),
      contact('chatty companion', advType: advTypeChat, key: keyOf(3)),
    ];
    await tester.pumpWidget(wrap(app, const TargetScreen()));
    await tester.pump();

    final search = find.byKey(const Key('repeater-search'));
    await tester.enterText(search, 'har');
    await tester.pump();
    expect(find.text('harper'), findsOneWidget);
    expect(find.text('riley'), findsNothing);
    expect(find.text('chatty companion'), findsNothing);

    await tester.tap(find.byTooltip('Clear search'));
    await tester.pump();
    expect(find.text('riley'), findsOneWidget);
    expect(find.text('harper'), findsOneWidget);

    await tester.enterText(search, 'zzz');
    await tester.pump();
    expect(find.text('No repeaters match "zzz".'), findsOneWidget);

    final keyPrefix = contact('x', key: keyOf(2)).publicKeyHex.substring(0, 8);
    await tester.enterText(search, keyPrefix);
    await tester.pump();
    expect(find.text('harper'), findsOneWidget);
    expect(find.text('riley'), findsNothing);
  });

  testWidgets('a short contact list shows the counts and offers a reload',
      (tester) async {
    final app = _RefreshCountingAppState()
      ..contacts = [contact('riley')]
      ..contactsReportedTotal = 3;
    await tester.pumpWidget(wrap(app, const TargetScreen()));
    await tester.pump();

    expect(find.text('The companion reported 3 contacts, but 1 arrived.'),
        findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, 'Reload contacts'));
    await tester.pump();
    expect(app.refreshCalls, 1);
  });

  testWidgets('the refresh action is available with a populated list',
      (tester) async {
    final app = _RefreshCountingAppState()..contacts = [contact('riley')];
    await tester.pumpWidget(wrap(app, const TargetScreen()));
    await tester.pump();

    await tester.tap(find.byKey(const Key('repeater-refresh')));
    await tester.pump();
    expect(app.refreshCalls, 1);
  });

  testWidgets('a refresh error keeps the loaded repeaters visible',
      (tester) async {
    final app = AppState()
      ..contacts = [contact('riley')]
      ..contactsError = 'Could not load contacts from the companion.';
    await tester.pumpWidget(wrap(app, const TargetScreen()));
    await tester.pump();

    expect(find.text('Could not load contacts from the companion.'),
        findsOneWidget);
    expect(find.text('riley'), findsOneWidget);
  });
}

class _RefreshCountingAppState extends AppState {
  int refreshCalls = 0;

  @override
  Future<void> refreshContacts() async {
    refreshCalls++;
  }
}

/// A distinct 32-byte key for a fixture contact.
List<int> keyOf(int seed) =>
    List<int>.generate(32, (i) => (seed * 31 + i) & 0xFF);
