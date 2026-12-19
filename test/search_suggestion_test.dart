// © 2026 Apurba Laskar
import 'package:byte/services.dart';
import 'package:byte/ui/screens/search_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers.dart';

void main() {
  late Services sv;
  setUp(() async {
    sv = await makeServices();
    Services.i = sv;
  });

  Future<SearchScreenState> show(WidgetTester t) async {
    t.view.physicalSize = const Size(780, 2400);
    t.view.devicePixelRatio = 2;
    addTearDown(t.view.reset);
    await t.pumpWidget(const MaterialApp(home: SearchScreen()));
    await t.pump(const Duration(milliseconds: 300));
    return t.state<SearchScreenState>(find.byType(SearchScreen));
  }

  testWidgets('tapping a suggestion fills the search bar and runs the search', (t) async {
    final st = await show(t);
    await t.enterText(find.byType(TextField), 'arij');
    // Debounce (220ms) + fake suggestion fetch.
    await t.pump(const Duration(milliseconds: 400));
    await t.pump();
    expect(find.text('arijit singh'), findsOneWidget);

    // Real tap: pointer down unfocuses the field first (web/iOS), which
    // used to remove the list before onTap fired.
    await t.tap(find.text('arijit singh'));
    await t.pump();
    expect(st.ctrl.text, 'arijit singh');
    expect(st.ctrl.selection.baseOffset, 'arijit singh'.length);
    expect(st.submitted, 'arijit singh');
    await t.pump(const Duration(milliseconds: 500));
    expect(st.loading, isFalse);
  });

  testWidgets('tapping the use arrow fills only, cursor at end, no submit', (t) async {
    final st = await show(t);
    await t.enterText(find.byType(TextField), 'arij');
    await t.pump(const Duration(milliseconds: 400));
    await t.pump();
    await t.tap(find.byIcon(Icons.north_west_rounded).first);
    await t.pump();
    expect(st.ctrl.text, 'arijit singh');
    expect(st.ctrl.selection.baseOffset, 'arijit singh'.length);
    expect(st.submitted, isNull);
    // Suggestion refresh debounce must not leak past the test.
    await t.pump(const Duration(milliseconds: 500));
  });
}
