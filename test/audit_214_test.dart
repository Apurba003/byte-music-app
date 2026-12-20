import 'dart:convert';

import 'package:byte/automix/planner.dart';
import 'package:byte/core/innertube.dart';
import 'package:byte/core/models.dart';
import 'package:byte/lyrics/lyrics_service.dart';
import 'package:byte/player/byte_handler.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers.dart';

class MapCache implements LyricsCache {
  final Map<String, String> m = {};
  @override
  String? read(String key) => m[key];
  @override
  void write(String key, String value) => m[key] = value;
}

void main() {
  group('2.0.14 sound level sync', () {
    test('quiet songs are boosted to the same level, never past full', () {
      expect(loudnessGain(-20), 1.0, reason: 'quiet song boosted');
      expect(loudnessGain(-15), 1.0);
      // 2.0.25: -15 LUFS target = web level (0.89 at reference -14).
      expect(loudnessGain(-14), closeTo(0.891, 0.001));
      expect(loudnessGain(-8), closeTo(0.447, 0.001), reason: 'loud song turned down');
      expect(loudnessGain(0), 0.21);
    });

    test('loudness fetch corrects the stored gain (web path)', () async {
      final sv = await makeServices();
      sv.settings.normalizeVolume = true;
      const it = Item(kind: ItemKind.song, id: 'loudAAAAAAA', title: 'Loud', artists: [ArtistRef('A')], durationSec: 200);
      sv.player.kickLoudness(it);
      final end = DateTime.now().add(const Duration(seconds: 5));
      while (sv.player.gainForTest(it.id) == null && DateTime.now().isBefore(end)) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      // Fake catalogue loudness is +3 dB → gain 0.63 with 1 dB headroom.
      expect(sv.player.gainForTest(it.id), closeTo(0.631, 0.01));
      await sv.player.disposeAll();
    });
  });

  group('2.0.14 clock slew', () {
    test('small report errors ease the rate, position never jumps', () {
      var wall = 100000;
      final clock = PositionClock(wallNow: () => wall);
      clock.set(10000, playing: true, hard: true);
      wall += 1000;
      expect(clock.nowMs, 11000);
      // Deck says 10.6 s (400 ms behind the clock): no jump back,
      // rate slows so the clock converges.
      clock.set(10600, playing: true);
      expect(clock.nowMs, 11000, reason: 'no visible jump');
      expect(clock.slewRate, lessThan(1));
      wall += 1000;
      expect(clock.nowMs, inInclusiveRange(11900, 11960));
      // Deck now ahead: rate speeds up, still no jump.
      final before = clock.nowMs;
      clock.set(before + 400, playing: true);
      expect(clock.nowMs, before);
      expect(clock.slewRate, greaterThan(1));
      wall += 1000;
      expect(clock.nowMs, greaterThan(before + 1000));
    });

    test('hard sets and big corrections apply at once', () {
      var wall = 0;
      final clock = PositionClock(wallNow: () => wall);
      clock.set(5000, playing: true, hard: true);
      wall += 500;
      clock.set(5200, playing: true, hard: true); // a seek
      expect(clock.nowMs, 5200);
      expect(clock.slewRate, 1);
      wall += 500;
      clock.set(20000, playing: true); // far off: hard correction
      expect(clock.nowMs, 20000);
      clock.set(20000, playing: false);
      wall += 5000;
      expect(clock.nowMs, 20000, reason: 'paused clock frozen');
    });
  });

  group('2.0.14 canonical audio lyrics', () {
    test('video lyrics are picked and cached for the audio cut', () async {
      const video = Item(kind: ItemKind.video, id: 'videoAAAAAA', title: 'Song', artists: [ArtistRef('A')], durationSec: 308);
      const audio = Item(kind: ItemKind.song, id: 'audioAAAAAA', title: 'Song', artists: [ArtistRef('A')], durationSec: 292);
      final cache = MapCache();
      final net = FakeNet((r, b) {
        if (r.url.host == 'lrclib.net' && r.url.path == '/api/get') {
          return jsonRes({'syncedLyrics': '[00:01.00]first line\n[00:05.00]second line\n[00:09.00]third line\n[00:13.00]fourth line', 'duration': 292});
        }
        return jsonRes({});
      });
      final svc = LyricsService(net, InnerTube(net), cache: cache)
        ..order = (() => ['lrclib'])
        ..off = (() => {'kugou', 'ytm', 'ytcaptions', 'files', 'addons', 'musixmatch'})
        ..canonicalAudio = ((_) async => audio);
      final l = await svc.forItem(video);
      expect(l.kind.name, 'synced');
      final get = net.log.firstWhere((r) => r.url.path == '/api/get');
      expect(get.url.queryParameters['duration'], '292', reason: 'audio duration, not video duration');
      expect(cache.m.keys, contains('ly3:audioAAAAAA:292'));
      expect(cache.m.keys.where((k) => k.contains('videoAAAAAA')), isEmpty);
    });
  });

  group('2.0.14 caption-align cache', () {
    test('shift is cached and reused without refetching captions', () async {
      const song = Item(kind: ItemKind.song, id: 'alignAAAAAA', title: 'Align Song', artists: [ArtistRef('A')], durationSec: 120);
      final lines = [
        for (var i = 0; i < 8; i++) '[00:${(10 + i * 10).toString().padLeft(2, '0')}.00]alpha$i bravo$i charlie$i',
      ].join('\n');
      var captionFetches = 0;
      FakeNet makeNet() => FakeNet((r, b) {
            if (r.url.host == 'lrclib.net' && r.url.path == '/api/get') {
              return jsonRes({'syncedLyrics': lines, 'duration': 120});
            }
            if (r.url.path.endsWith('/player')) {
              return jsonRes({
                'captions': {
                  'playerCaptionsTracklistRenderer': {
                    'captionTracks': [
                      {'baseUrl': 'https://www.youtube.com/api/timedtext?v=alignAAAAAA&lang=en', 'languageCode': 'en'},
                    ],
                  },
                },
              });
            }
            if (r.url.path == '/api/timedtext') {
              captionFetches++;
              return jsonRes({
                'events': [
                  for (var i = 0; i < 8; i++)
                    {
                      'tStartMs': 16000 + i * 10000,
                      'segs': [
                        {'utf8': 'alpha$i bravo$i charlie$i'},
                      ],
                    },
                ],
              });
            }
            return jsonRes({});
          });
      final cache = MapCache();
      LyricsService svc(FakeNet net) => LyricsService(net, InnerTube(net), cache: cache)
        ..order = (() => ['lrclib'])
        ..off = (() => {'kugou', 'ytm', 'ytcaptions', 'files', 'addons', 'musixmatch'});
      final first = await svc(makeNet()).forItem(song);
      expect(first.shiftedMs, inInclusiveRange(5500, 6500));
      expect(cache.m.keys.where((k) => k.startsWith('align:')), hasLength(1));
      final alignEntry = jsonDecode(cache.m.entries.firstWhere((e) => e.key.startsWith('align:')).value) as Map;
      expect((alignEntry['sh'] as num).toInt(), first.shiftedMs);
      // Drop the final lyrics cache: the shift cache alone must re-align
      // the freshly fetched lines, with no second caption fetch.
      cache.m.removeWhere((k, _) => k.startsWith('ly3:'));
      final second = await svc(makeNet()).forItem(song);
      expect(second.shiftedMs, first.shiftedMs);
      expect(second.lines.first.startMs, first.lines.first.startMs);
      expect(captionFetches, 1, reason: 'captions fetched once, shift reused');
    });
  });
}
