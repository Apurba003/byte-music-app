// © 2026 Apurba Laskar
import 'package:byte/core/models.dart';
import 'package:byte/core/platform_caps.dart';
import 'package:byte/data/cloud_sync.dart';
import 'package:byte/data/downloads.dart';
import 'package:byte/services.dart';
import 'package:byte/ui/screens/settings_pages.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers.dart';

Item song(String id) => Item(kind: ItemKind.song, id: id, title: 'Song $id', artists: const [ArtistRef('A')]);

void main() {
  late Services sv;
  setUp(() async {
    sv = await makeServices();
    Services.i = sv;
    // Downloads must never reach the network in these tests.
    sv.settings.downloadWifiOnly = true;
    sv.downloads.waitForWifi = () => Future<void>.delayed(const Duration(days: 1));
  });
  tearDown(() => debugPretendWeb = false);

  test('download enqueue: counts new, skips done/queued/local, retries failed', () {
    final d = sv.downloads;
    d.tasks['done1'] = DlTask(song('done1'), state: DlState.done, progress: 1);
    d.tasks['fail1'] = DlTask(song('fail1'), state: DlState.failed);
    // Download all again (web: no library record for done1) must not
    // re-download the finished song.
    expect(d.enqueue([song('done1'), song('done1')]), 0);
    expect(d.task('done1')!.state, DlState.done);
    expect(d.enqueue([song('fail1'), song('local:/x.mp3'), song('new1'), song('new1')]), 2);
    expect(d.enqueue([song('new1')]), 0); // already queued/running
  });

  test('deleting a playlist clears its pin, order, downloaded flag and played mark', () async {
    final lib = sv.library;
    final p = await lib.createPlaylist('Audit delete');
    await lib.setPinned(p.id, true);
    await lib.setPlaylistDownloaded(p.id, true);
    await lib.notePlaylistPlayed(p.id);
    await lib.deletePlaylist(p.id);
    expect(lib.playlist(p.id), isNull);
    expect(lib.isPinned(p.id), isFalse);
    expect(lib.downloadedPlaylists.contains(p.id), isFalse);
    expect(lib.playlistPlayed.containsKey(p.id), isFalse);
  });

  test('reorder guards: stale indices do not crash', () async {
    final lib = sv.library;
    final p = await lib.createPlaylist('Audit reorder', items: [song('r1')]);
    await lib.reorderPlaylistItem(p.id, 5, 0);
    await lib.reorderPlaylistItem(p.id, -1, 0);
    await lib.reorderPlaylists(999, 0);
    expect(lib.playlist(p.id)!.items.map((e) => e.id), ['r1']);
  });

  test('phone-only settings never sync to the web or another phone', () {
    for (final k in ['ltSaved', 'downloadDir', 'appIcon', 'lockPlayer', 'eqOn', 'eqPreset', 'eqBands']) {
      expect(CloudSync.deviceSettings.contains(k), isTrue, reason: k);
    }
  });

  Future<void> show(WidgetTester t, Widget w) async {
    t.view.physicalSize = const Size(780, 6000);
    t.view.devicePixelRatio = 2;
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(home: w));
    await t.pump(const Duration(milliseconds: 300));
  }

  testWidgets('web: Downloads settings shows quality only, no phone-only switches', (t) async {
    debugPretendWeb = true;
    await show(t, const DownloadSettingsScreen());
    expect(find.text('Download quality'), findsOneWidget);
    expect(find.text('Download on Wi-Fi only'), findsNothing);
    expect(find.text('Keep downloaded playlists updated'), findsNothing);
    expect(find.text('Downloaded songs'), findsNothing);
    expect(find.text('Delete all downloads'), findsNothing);
  });

  testWidgets('web: Storage has no song-cache or temp-file dummy rows', (t) async {
    debugPretendWeb = true;
    await show(t, const StorageScreen());
    expect(find.byKey(const ValueKey('song-cache-folder')), findsNothing);
    expect(find.byKey(const ValueKey('song-cache-limit')), findsNothing);
    expect(find.byKey(const ValueKey('clear-song-cache')), findsNothing);
    expect(find.text('Temporary files'), findsNothing);
    expect(find.byKey(const ValueKey('clear-image-cache')), findsOneWidget);
    expect(find.text('Clear cache'), findsOneWidget);
  });

  testWidgets('web: Automix rows hidden and crossfade is not blocked by it', (t) async {
    debugPretendWeb = true;
    sv.settings.automix = true;
    await show(t, const PlaybackScreen());
    expect(find.text('Automix'), findsNothing);
    expect(find.text('Automix performance'), findsNothing);
    final slider = t.widget<Slider>(find.byType(Slider).first);
    expect(slider.onChanged, isNotNull);
  });
}
