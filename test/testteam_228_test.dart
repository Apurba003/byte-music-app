// © 2026 Apurba Laskar
// TEST TEAM (independent of build team) — 2.0.28 acceptance:
// 1) Liked Download All: SAB gaane, background/resume, fail par queue na ruke
// 2) Gaana ruk-ruk lag: download playback ko starve na kare
// 3) Sab gaane highest quality fetch
import 'dart:async';

import 'package:byte/core/models.dart';
import 'package:byte/core/streams.dart';
import 'package:byte/data/downloads.dart';
import 'package:byte/data/settings.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers.dart';

Item song(String id) =>
    Item(kind: ItemKind.song, id: id, title: 'Song $id', artists: const [ArtistRef('A')]);

Future<void> until(bool Function() ok, {String what = 'condition'}) async {
  for (var i = 0; i < 400; i++) {
    if (ok()) return;
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
  fail('timed out waiting for $what');
}

Map<String, dynamic> player(List<Map<String, dynamic>> fmts) => {
      '_client': 'ANDROID_VR',
      'streamingData': {'adaptiveFormats': fmts}
    };

Map<String, dynamic> fmt(int itag, String mime, int kbps, {bool drc = false}) => {
      'itag': itag,
      'mimeType': mime,
      'bitrate': kbps * 1000,
      'url': 'https://example.com/$itag?expire=9999999999',
      if (drc) 'isDrc': true,
    };

void main() {
  group('highest quality', () {
    test('320 AAC beats 160 Opus; 256 beats 160; Opus160 beats AAC128', () {
      final p = player([
        fmt(1, 'audio/webm; codecs="opus"', 160),
        fmt(2, 'audio/mp4; codecs="mp4a.40.2"', 320),
        fmt(3, 'audio/mp4; codecs="mp4a.40.2"', 128),
      ]);
      expect(pickAudioStream(p, AudioQuality.high)!.bitrate, 320000);
      final p2 = player([
        fmt(1, 'audio/webm; codecs="opus"', 160),
        fmt(3, 'audio/mp4; codecs="mp4a.40.2"', 128),
      ]);
      expect(pickAudioStream(p2, AudioQuality.high)!.itag, 1);
    });

    test('iOS preferMp4: sabse high MP4, low wala nahi', () {
      final p = player([
        fmt(1, 'audio/webm; codecs="opus"', 160),
        fmt(2, 'audio/mp4; codecs="mp4a.40.2"', 64),
        fmt(3, 'audio/mp4; codecs="mp4a.40.2"', 256),
      ]);
      final s = pickAudioStream(p, AudioQuality.high, preferMp4: true)!;
      expect(s.bitrate, 256000);
      expect(s.isMp4, isTrue);
    });

    test('DRC duplicate high bitrate par bhi original jeete', () {
      final p = player([
        fmt(1, 'audio/webm; codecs="opus"', 160),
        fmt(2, 'audio/webm; codecs="opus"', 320, drc: true),
      ]);
      expect(pickAudioStream(p, AudioQuality.high)!.itag, 1);
    });

    test('settings default: wifi/mobile/download teeno Best', () {
      final s = Settings();
      expect(s.wifiQuality, AudioQuality.high);
      expect(s.mobileQuality, AudioQuality.high);
      expect(s.downloadQuality, AudioQuality.high);
    });
  });

  group('liked download all', () {
    late Downloads d;
    setUp(() async {
      final sv = await makeServices();
      d = sv.downloads;
      d.stallTimeout = const Duration(milliseconds: 500);
      d.webStallTimeout = const Duration(milliseconds: 500);
      d.retryDelay = (_) => const Duration(milliseconds: 10);
      d.webSpacing = Duration.zero;
    });

    test('25 liked: hang+fail+slow-progress mix, baki sab done', () async {
      d.debugRunner = (t, progress) async {
        if (t.item.id == 'hang') await Completer<void>().future;
        if (t.item.id == 'bad') throw StateError('no link');
        if (t.item.id == 'slow') {
          // Dheere lekin progress ho raha hai: watchdog maarna nahi chahiye.
          for (var i = 1; i <= 10; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 120));
            progress(i / 10);
          }
          return;
        }
        await Future<void>.delayed(const Duration(milliseconds: 15));
        progress(1);
      };
      d.enqueue([song('hang'), song('bad'), song('slow'),
        for (var i = 0; i < 22; i++) song('t$i')]);
      await until(() => d.doneCount == 23 && d.failedCount == 2,
          what: '23 done 2 failed, got done=${d.doneCount} failed=${d.failedCount} active=${d.activeCount}');
      expect(d.task('slow')!.state, DlState.done);
      expect(d.activeCount, 0);
    });

    test('Download All double-tap: duplicate download nahi', () async {
      var runs = 0;
      d.debugRunner = (t, progress) async {
        runs++;
        await Future<void>.delayed(const Duration(milliseconds: 30));
        progress(1);
      };
      final list = [for (var i = 0; i < 6; i++) song('dup$i')];
      d.enqueue(list);
      d.enqueue(list); // dusra tap turant
      await until(() => d.doneCount == 6, what: '6 done');
      expect(runs, 6);
    });

    test('queue chalte hue naye liked add: woh bhi download', () async {
      d.debugRunner = (t, progress) async {
        await Future<void>.delayed(const Duration(milliseconds: 40));
        progress(1);
      };
      d.enqueue([for (var i = 0; i < 4; i++) song('q$i')]);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      d.enqueue([for (var i = 4; i < 8; i++) song('q$i')]);
      await until(() => d.doneCount == 8, what: '8 done');
      expect(d.failedCount, 0);
    });
  });
}
