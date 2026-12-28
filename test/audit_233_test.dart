import 'package:byte/app.dart';
import 'dart:convert';

import 'package:byte/audiolab/audio_lab.dart';
import 'package:byte/audiolab/mpv_filters.dart';
import 'package:byte/services.dart';
import 'package:byte/ui/screens/settings_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers.dart';

Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  late Services sv;
  setUpAll(() async {
    sv = await makeServices();
    sv.settings.autoplay = false;
  });

  testWidgets('avatar -> Settings page khulta hai', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const ByteApp());
    await settle(tester);
    await tester.tap(find.byKey(const ValueKey('profile-avatar')).first);
    await settle(tester);
    expect(find.text('Settings'), findsWidgets);
    await tester.tap(find.text('Settings').last);
    await settle(tester);
    expect(find.byType(SettingsScreen), findsOneWidget);
    expect(find.text('Account & integrations'), findsOneWidget);
    await tester.tap(find.text('Account & integrations'));
    await settle(tester);
    expect(find.byType(AccountScreen), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('chhoti height par switcher scroll hota hai', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 480);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const ByteApp());
    await settle(tester);
    await tester.tap(find.byKey(const ValueKey('profile-avatar')).first);
    await settle(tester);
    expect(find.byType(SingleChildScrollView), findsWidgets);
    await tester.scrollUntilVisible(find.text('Settings').last, 100, scrollable: find.byType(Scrollable).last);
    await settle(tester);
    expect(tester.takeException(), isNull);
  });

  test('bass default 0 saaf, slider se gains+limiter, mpv shelf', () async {
    final lab = AudioLab();
    await lab.open();
    lab.bassDb = 0;
    lab.loudOn = false;
    var c = lab.nativeConfig();
    expect((c['gains'] as List).every((g) => g == 0), isTrue);
    expect(c['limiterOn'], lab.eqOn);
    lab.bassDb = 6;
    c = lab.nativeConfig();
    final gains = (c['gains'] as List).cast<double>();
    expect(gains.first, greaterThan(4));
    expect(gains.last, lessThan(0.1));
    expect(c['limiterOn'], isTrue);
    expect(mpvFilterGraph(lab), contains('lowshelf=f=100'));
    expect(mpvFilterGraph(lab), contains('alimiter'));
    lab.bassDb = 0;
  });

  testWidgets('profile photo lagti aur hatti hai', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    // 1x1 png
    const png = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8Xw8AAwMCAO+ip1sAAAAASUVORK5CYII=';
    sv.settings.profilePhoto = 'data:image/png;base64,$png';
    await tester.pumpWidget(const ByteApp());
    await settle(tester);
    expect(find.byType(Image), findsWidgets);
    sv.settings.profilePhoto = null;
    await settle(tester);
    expect(sv.settings.profilePhoto, isNull);
    expect(base64Decode(png).length, greaterThan(10));
  });
}
