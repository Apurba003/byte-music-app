// 2.0.34 regression: Settings blank safed page, Audio Lab ke alag
// Bass Booster / Sound Booster, Liked Songs Download All button.
import 'package:byte/app.dart';
import 'package:byte/audiolab/audio_lab.dart';
import 'package:byte/audiolab/mpv_filters.dart';
import 'package:byte/core/models.dart';
import 'package:byte/data/downloads.dart' show DlState;
import 'package:byte/services.dart';
import 'package:byte/ui/page.dart';
import 'package:byte/ui/screens/audio_lab_screen.dart';
import 'package:byte/ui/screens/library_pages.dart';
import 'package:byte/ui/screens/settings_screen.dart';
import 'package:byte/ui/shell.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers.dart';

Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 12; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Future<void> openSettingsFromAvatar(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('profile-avatar')).hitTestable().first);
  await settle(tester);
  await tester.ensureVisible(find.text('Settings').last);
  await settle(tester);
  await tester.tap(find.text('Settings').last);
  await settle(tester);
}

void expectSettingsVisible(WidgetTester tester) {
  expect(find.byType(SettingsScreen), findsOneWidget);
  expect(find.text('Account & integrations').hitTestable(), findsOneWidget, reason: 'Settings blank safed page hai');
  expect(tester.takeException(), isNull);
}

void main() {
  late Services sv;
  setUpAll(() async {
    sv = await makeServices();
    sv.settings.autoplay = false;
    for (var i = 0; i < 5; i++) {
      await sv.library.setLiked(
        Item(id: 'probe$i'.padRight(11, 'P'), kind: ItemKind.song, title: 'Probe $i', artists: const [ArtistRef('A')]),
        true,
      );
    }
  });

  setUp(() {
    SubPage.forgetScroll();
    sv.lab.bassDb = 0;
    sv.lab.soundBoostDb = 0;
    sv.lab.loudOn = false;
    sv.lab.eqOn = false;
    AudioLabEngine.current = null;
  });

  // ── 1. Settings blank page ──────────────────────────────────────────
  testWidgets('Account sheet -> Settings: content dikhta hai (Home se)', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const ByteApp());
    await settle(tester);
    await openSettingsFromAvatar(tester);
    expectSettingsVisible(tester);
  });

  testWidgets('Liked Songs page se avatar -> Settings: content dikhta hai', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const ByteApp());
    await settle(tester);
    ShellState.current!.select(2);
    await settle(tester);
    await tester.scrollUntilVisible(find.text('Liked Songs').first, 200, scrollable: find.byType(Scrollable).hitTestable().first);
    await settle(tester);
    await tester.tap(find.text('Liked Songs').hitTestable().first);
    await settle(tester);
    expect(find.byType(LikedScreen), findsOneWidget);
    await openSettingsFromAvatar(tester);
    expectSettingsVisible(tester);
  });

  testWidgets('wide screen par avatar -> Settings: content dikhta hai', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 800);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const ByteApp());
    await settle(tester);
    await openSettingsFromAvatar(tester);
    expectSettingsVisible(tester);
  });

  testWidgets('chhoti height par Settings bottom scroll, badi height par dobara open: blank nahi', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 500);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const ByteApp());
    await settle(tester);
    await openSettingsFromAvatar(tester);
    await tester.drag(find.byType(CustomScrollView).hitTestable().last, const Offset(0, -4000));
    await settle(tester);
    await tester.tap(find.byTooltip('Back').hitTestable().first);
    await settle(tester);
    // Window badi ho gayi: yaad kiya offset ab content se aage hai.
    // Pehle yahi blank safed page banata tha; ab clamp hoke content dikhe.
    tester.view.physicalSize = const Size(390, 1400);
    await settle(tester);
    await openSettingsFromAvatar(tester);
    expect(find.byType(SettingsScreen), findsOneWidget);
    final about = find.textContaining('About').hitTestable();
    expect(about, findsWidgets, reason: 'Settings blank safed page hai');
    // Content viewport ke andar chipka hua hai, upar latka hua nahi:
    // About row neeche ke hisse mein hai, uske upar baaki rows hain.
    expect(tester.getTopLeft(about.first).dy, greaterThan(700));
    expect(tester.takeException(), isNull);
  });

  testWidgets('Settings search karke back, dobara open: content dikhta hai', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const ByteApp());
    await settle(tester);
    await openSettingsFromAvatar(tester);
    await tester.tap(find.byType(TextField).hitTestable().first);
    await settle(tester);
    await tester.enterText(find.byType(TextField).hitTestable().first, 'audio');
    await settle(tester);
    await tester.tap(find.byTooltip('Back').hitTestable().first);
    await settle(tester);
    await openSettingsFromAvatar(tester);
    expectSettingsVisible(tester);
  });

  // ── 2. Audio Lab: Bass Booster + Sound Booster alag-alag ───────────
  test('dono booster default 0, normal sound saaf, limiter off', () {
    final lab = AudioLab()..openForTest();
    expect(lab.bassDb, 0);
    expect(lab.soundBoostDb, 0);
    final c = lab.nativeConfig();
    expect((c['gains'] as List).every((g) => g == 0), isTrue);
    expect(c['inputGain'], 0);
    expect(c['limiterOn'], isFalse);
    expect(mpvFilterGraph(lab), isEmpty);
  });

  test('Bass Booster sirf bass badhata hai, Sound Booster sirf tez karta hai', () {
    final lab = AudioLab()..openForTest();
    lab.bassDb = 6;
    var c = lab.nativeConfig();
    final gains = (c['gains'] as List).cast<double>();
    expect(gains.first, greaterThan(4), reason: 'neeche wali band boost');
    expect(gains.last, lessThan(0.1), reason: 'upar wali band saaf');
    expect(c['inputGain'], lessThanOrEqualTo(2.0), reason: 'bass se overall tez nahi');
    expect(c['limiterOn'], isTrue);
    expect(mpvFilterGraph(lab), contains('lowshelf=f=100'));
    expect(mpvFilterGraph(lab), contains('alimiter'));

    lab.bassDb = 0;
    lab.soundBoostDb = 6;
    c = lab.nativeConfig();
    expect((c['gains'] as List).every((g) => g == 0), isTrue, reason: 'sound boost se bass/EQ nahi badla');
    expect(c['inputGain'], 6, reason: 'sirf awaaz tez');
    expect(c['mbcOn'], isFalse, reason: 'Loudness compression alag, band hai');
    expect(c['limiterOn'], isTrue);
    expect(mpvFilterGraph(lab), contains('volume=6.00dB'));
    expect(mpvFilterGraph(lab), contains('alimiter'));
    expect(mpvFilterGraph(lab), isNot(contains('lowshelf')));
  });

  test('dono booster full + loudness: limiter guard total gain cap karta hai', () {
    final lab = AudioLab()..openForTest();
    lab.bassDb = 6;
    lab.soundBoostDb = 12;
    lab.loudOn = true;
    lab.loudBoost = 12;
    final c = lab.nativeConfig();
    expect(c['inputGain'], lessThanOrEqualTo(8.0 - 6), reason: 'awaaz fate nahi');
    expect(c['limiterOn'], isTrue);
    // Slider range se bahar value bhi clamp hoti hai
    lab.soundBoostDb = 99;
    expect(lab.soundBoostDb, 12);
    lab.bassDb = 99;
    expect(lab.bassDb, 6);
  });

  testWidgets('Audio effects page par dono alag slider, independent asar', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MaterialApp(home: LabEffectsScreen()));
    await settle(tester);
    await tester.scrollUntilVisible(find.text('Bass Booster'), 200, scrollable: find.byType(Scrollable).first);
    await settle(tester);
    expect(find.text('Bass Booster'), findsOneWidget);
    expect(find.text('Sound Booster'), findsOneWidget);
    Slider sliderOf(String key) =>
        tester.widget<Slider>(find.descendant(of: find.byKey(ValueKey(key)), matching: find.byType(Slider)));
    expect(sliderOf('fx-bass-booster').value, 0);
    expect(sliderOf('fx-sound-booster').value, 0);
    expect(sliderOf('fx-bass-booster').onChanged, isNotNull);
    expect(sliderOf('fx-sound-booster').onChanged, isNotNull);
    sliderOf('fx-bass-booster').onChanged!(3);
    await settle(tester);
    expect(sv.lab.bassDb, 3);
    expect(sv.lab.soundBoostDb, 0, reason: 'bass se sound boost nahi badla');
    sliderOf('fx-sound-booster').onChanged!(5);
    await settle(tester);
    expect(sv.lab.soundBoostDb, 5);
    expect(sv.lab.bassDb, 3, reason: 'sound boost se bass nahi badla');
    expect(tester.takeException(), isNull);
  });

  testWidgets('platform na kar sake to dono slider grey + sach note', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    AudioLabEngine.current = SoundCaps.web;
    addTearDown(() => AudioLabEngine.current = null);
    await tester.pumpWidget(const MaterialApp(home: LabEffectsScreen()));
    await settle(tester);
    await tester.scrollUntilVisible(find.text('Bass Booster'), 200, scrollable: find.byType(Scrollable).first);
    await settle(tester);
    Slider sliderOf(String key) =>
        tester.widget<Slider>(find.descendant(of: find.byKey(ValueKey(key)), matching: find.byType(Slider)));
    expect(sliderOf('fx-bass-booster').onChanged, isNull, reason: 'dummy slider nahi');
    expect(sliderOf('fx-sound-booster').onChanged, isNull, reason: 'dummy slider nahi');
    expect(find.textContaining('Bass Booster: not available'), findsOneWidget);
    expect(find.textContaining('Sound Booster: not available'), findsOneWidget);
  });

  // ── 3. Liked Songs Download All ─────────────────────────────────────
  testWidgets('Liked header mein Play/Shuffle ke saath Download all, ek tap queue + progress + skip + retry', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    final d = sv.downloads;
    d.tasks.clear();
    d.maxAttempts = 1;
    d.stallTimeout = const Duration(milliseconds: 200);
    d.retryDelay = (_) => Duration.zero;
    final ran = <String>[];
    var failFirst = true;
    d.debugRunner = (t, progress) async {
      ran.add(t.item.id);
      progress(0.5);
      if (failFirst && ran.length == 1) throw StateError('net gaya');
      progress(1);
    };
    addTearDown(() {
      d.debugRunner = null;
      d.tasks.clear();
      d.stallTimeout = const Duration(seconds: 45);
      d.maxAttempts = 3;
    });

    await tester.pumpWidget(const ByteApp());
    await settle(tester);
    ShellState.current!.select(2);
    await settle(tester);
    await tester.scrollUntilVisible(find.text('Liked Songs').first, 200, scrollable: find.byType(Scrollable).hitTestable().first);
    await settle(tester);
    await tester.tap(find.text('Liked Songs').hitTestable().first);
    await settle(tester);
    expect(find.byType(LikedScreen), findsOneWidget);
    // Teeno button header mein saaf dikhte hain
    expect(find.text('Play').hitTestable(), findsOneWidget);
    expect(find.text('Shuffle').hitTestable(), findsOneWidget);
    final dlBtn = find.byKey(const ValueKey('liked-download-all'));
    expect(dlBtn.hitTestable(), findsOneWidget);
    expect(find.text('Download all').hitTestable(), findsOneWidget);
    // Download all Play/Shuffle ke neeche poori width mein hai
    expect(tester.getSize(dlBtn).width, greaterThan(300));
    expect(tester.getTopLeft(dlBtn).dy, greaterThan(tester.getTopLeft(find.text('Play')).dy));

    await tester.tap(dlBtn);
    await settle(tester);
    // Saare 5 queue hue, 4 done, 1 failed; button par retry label
    expect(d.tasks.length, 5);
    expect(d.tasks.values.where((t) => t.state == DlState.done).length, 4);
    expect(d.tasks.values.where((t) => t.state == DlState.failed).length, 1);
    expect(find.textContaining('failed — tap to retry').hitTestable(), findsOneWidget);

    // Dobara tap: sirf failed retry hota hai, downloaded skip
    failFirst = false;
    ran.clear();
    await tester.tap(find.byKey(const ValueKey('liked-download-all')));
    await settle(tester);
    expect(ran.length, 1, reason: 'downloaded skip, sirf failed retry');
    expect(d.tasks.values.every((t) => t.state == DlState.done), isTrue);
    expect(find.text('All downloaded').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
