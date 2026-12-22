// © 2026 Apurba Laskar
// 2.0.28: Liked → Download all sirf 1-2 gaane download karta tha.
// Root cause (reproduced before the fix: 10 liked, first 2 resolves hang
// -> running:2, queued:8, done:0 forever): both parallel slots could
// block on one hung resolve/fetch with no timeout, so the rest of the
// queue never started; a failed song was never retried either.
import 'dart:async';
import 'dart:io';

import 'package:byte/core/models.dart';
import 'package:byte/data/downloads.dart';
import 'package:byte/data/library.dart' show DownloadRecord;
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

import 'helpers.dart';

Item song(String id) => Item(kind: ItemKind.song, id: id, title: 'Song $id', artists: const [ArtistRef('A')]);

Future<void> until(bool Function() ok, {String what = 'condition'}) async {
  for (var i = 0; i < 200; i++) {
    if (ok()) return;
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
  fail('timed out waiting for $what');
}

void main() {
  late Downloads d;
  setUp(() async {
    final sv = await makeServices();
    d = sv.downloads;
    d.stallTimeout = const Duration(milliseconds: 400);
    d.webStallTimeout = const Duration(milliseconds: 400);
    d.retryDelay = (_) => const Duration(milliseconds: 10);
    d.webSpacing = Duration.zero;
  });

  test('10 liked download all: 10/10 done, at most 2 at a time', () async {
    var running = 0, peak = 0;
    final seenProgress = <double>[];
    d.debugRunner = (t, progress) async {
      running++;
      peak = running > peak ? running : peak;
      progress(0.5);
      seenProgress.add(t.progress);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      progress(1);
      running--;
    };
    expect(d.enqueue([for (var i = 0; i < 10; i++) song('a$i')]), 10);
    await until(() => d.doneCount == 10, what: '10 done');
    expect(d.failedCount, 0);
    expect(peak, lessThanOrEqualTo(2));
    expect(seenProgress, contains(0.5)); // progress dikhta hai
  });

  test('one song always fails, one fails twice: baki sab download, queue rukti nahi', () async {
    final tries = <String, int>{};
    d.debugRunner = (t, progress) async {
      tries[t.item.id] = (tries[t.item.id] ?? 0) + 1;
      await Future<void>.delayed(const Duration(milliseconds: 10));
      if (t.item.id == 'bad') throw StateError('no link');
      if (t.item.id == 'flaky' && tries[t.item.id]! < 3) throw StateError('link expired');
      progress(1);
    };
    d.enqueue([song('bad'), song('flaky'), for (var i = 0; i < 8; i++) song('b$i')]);
    await until(() => d.doneCount == 9 && d.failedCount == 1, what: '9 done 1 failed');
    expect(tries['bad'], 3); // retry hua, phir failed mark, queue aage badhi
    expect(tries['flaky'], 3);
    expect(d.task('flaky')!.state, DlState.done);
    expect(d.activeCount, 0);
  });

  test('first 2 hang forever: watchdog abandons, baki 8 download, zombie late finish ignored', () async {
    final zombies = <String, Completer<void>>{};
    d.debugRunner = (t, progress) async {
      if (t.item.id.startsWith('hang')) {
        final c = zombies.putIfAbsent('${t.item.id}-${t.attempts}', Completer<void>.new);
        await c.future; // koi progress nahi, kabhi khatam nahi
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
      progress(1);
    };
    d.enqueue([song('hang1'), song('hang2'), for (var i = 3; i <= 10; i++) song('c$i')]);
    await until(() => d.doneCount == 8 && d.failedCount == 2, what: '8 done 2 failed ${d.tasks.values.map((t) => '${t.item.id}:${t.state.name}:a${t.attempts}').join(' ')}');
    // Abandoned attempts finally "succeed" late: state badalna nahi chahiye.
    for (final c in zombies.values) {
      if (!c.isCompleted) c.complete();
    }
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(d.doneCount, 8);
    expect(d.task('hang1')!.state, DlState.failed);
    expect(d.task('hang1')!.attempts, 3);
  });

  test('web engine: ek-ek karke sequential, hidden/resume par bhi sab complete', () async {
    d.debugForceWeb = true;
    var running = 0, peak = 0;
    d.debugRunner = (t, progress) async {
      running++;
      peak = running > peak ? running : peak;
      await Future<void>.delayed(const Duration(milliseconds: 20));
      progress(1);
      running--;
    };
    d.enqueue([for (var i = 0; i < 10; i++) song('w$i')]);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    d.resumeDownloads(); // tab hidden se wapas / app foreground
    await until(() => d.doneCount == 10, what: 'web 10 done');
    expect(peak, 1);
    expect(d.failedCount, 0);
  });

  test('background freeze ke baad resume: atka attempt requeue hoke complete', () async {
    d.stallTimeout = const Duration(minutes: 5); // watchdog background mein frozen tha
    d.debugRunner = (t, progress) async {
      if (t.attempts == 1) await Completer<void>().future; // background mein atka
      progress(1);
    };
    d.enqueue([song('bg1'), song('bg2')]);
    await until(() => d.tasks.values.every((t) => t.state == DlState.running), what: 'both running');
    // App background gaya, process freeze, wapas aaya: activity purani hai.
    for (final t in d.tasks.values) {
      t.lastActivity = DateTime.now().subtract(const Duration(minutes: 10));
    }
    d.resumeDownloads();
    await until(() => d.doneCount == 2, what: 'resumed 2 done ${d.tasks.values.map((t) => '${t.item.id}:${t.state.name}:a${t.attempts}').join(' ')}');
    expect(d.task('bg1')!.attempts, 2);
  });

  test('persisted queue app restart par restore hoke download hoti hai; downloaded skip', () async {
    final sv = await makeServices();
    final lib = sv.library;
    await lib.putDownload(DownloadRecord(
        item: song('already'), path: '/x/already.m4a', bytes: 10, mime: 'audio/mp4', at: DateTime.now()));
    expect(d.enqueue([song('already')]), 0); // pehle se downloaded: skip

    final box = await Hive.openBox('download_queue');
    await box.clear();
    await box.put('restored1', song('restored1').encode());
    d.debugRunner = (t, progress) async => progress(1);
    await d.restoreQueue();
    await until(() => d.task('restored1')?.state == DlState.done, what: 'restored done');
  });

  // ── Stutter (gaana ruk-ruk ke): background fetch playback ko bandwidth
  // nahi cheen sakta. Pehle 2 download + Automix prefetch full speed par
  // chalte the, streamed gaana buffer dry ho jata tha.
  test('fetchToFile rate cap: background download throttled, file pura', () async {
    final data = List<int>.filled(192 * 1024, 7);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final sub = server.listen((req) async {
      final range = req.headers.value(HttpHeaders.rangeHeader);
      var start = 0;
      if (range != null) {
        start = int.parse(range.split('=')[1].split('-')[0]);
        req.response.statusCode = 206;
      }
      req.response.add(data.sublist(start));
      await req.response.close();
    });
    addTearDown(() async {
      await sub.cancel();
      await server.close(force: true);
    });
    final out = File('${Directory.systemTemp.path}/byte228_${DateTime.now().microsecondsSinceEpoch}.bin');
    addTearDown(() => out.delete().catchError((_) => out));
    final sw = Stopwatch()..start();
    await HttpOverrides.runWithHttpOverrides(
      () => fetchToFile(Uri.parse('http://127.0.0.1:${server.port}/song'), out, data.length, null, (_) {},
          rateCap: () => 64 * 1024),
      _RealHttpOverrides(),
    );
    sw.stop();
    expect(await out.length(), data.length);
    // 192 KB at 64 KB/s: pehla window turant, baaki 2 window ruk ke.
    expect(sw.elapsedMilliseconds, greaterThanOrEqualTo(1800),
        reason: 'throttle laga hi nahi: ${sw.elapsedMilliseconds}ms');
  });

  test('playback chalte hue download ek-ek karke, band hote hi 2 parallel', () async {
    var streaming = true;
    d.playbackStreaming = () => streaming;
    var running = 0, peakWhileStreaming = 0, peakAfter = 0;
    d.debugRunner = (t, progress) async {
      running++;
      if (streaming) {
        peakWhileStreaming = running > peakWhileStreaming ? running : peakWhileStreaming;
      } else {
        peakAfter = running > peakAfter ? running : peakAfter;
      }
      await Future<void>.delayed(const Duration(milliseconds: 40));
      progress(1);
      running--;
    };
    d.enqueue([for (var i = 0; i < 4; i++) song('p$i')]);
    await until(() => d.doneCount == 2, what: '2 done while streaming');
    expect(peakWhileStreaming, 1);
    streaming = false;
    d.enqueue([song('p4'), song('p5')]);
    await until(() => d.doneCount == 6, what: 'all 6 done');
    expect(peakAfter, 2);
  });
}


class _RealHttpOverrides extends HttpOverrides {}
