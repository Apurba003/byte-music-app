// ignore_for_file: unnecessary_overrides
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:byte/core/models.dart';
import 'package:byte/data/downloads.dart';
import 'package:audio_service/audio_service.dart';
import 'package:byte/player/byte_handler.dart';
import 'package:byte/player/queue.dart' as q;
import 'package:byte/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers.dart';

Item s(String id, {int sec = 200}) => Item(
  kind: ItemKind.song,
  id: id,
  title: 'Song $id',
  artists: const [ArtistRef('A')],
  durationSec: sec,
);

// Intentional: super creates the real client, bypassing flutter_test's mock.
class _RealHttp extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context);
}

/// 2.0.4 QA: song-change races (latest tap wins, old audio stops, clock
/// frozen while loading, pause/play/stop during the fetch) and the
/// download writer's guards. The catalogue answer for a "slow" song is
/// held on a gate so the loading state can be inspected mid-flight.
void main() {
  late Services sv;
  late ByteAudioHandler p;
  final gates = <String, Completer<void>>{};

  setUp(() async {
    gates.clear();
    sv = await makeServices(
      net: FakeNet((r, body) async {
        if (r.url.toString().contains('/player')) {
          final id = (jsonDecode(body) as Map)['videoId'] as String;
          final gate = gates[id];
          if (gate != null) await gate.future;
        }
        return catalogue(r, body);
      }),
    );
    p = sv.player;
    // Shuffle/repeat persist in the shared Hive dir across tests in this
    // file: the shuffle test's playItems(shuffle: true) remembered
    // shuffle=true, so every later test's handler inherited it and its
    // queue order was randomised — hidden auto-advance went A->C (not
    // A->B) about half the time, the Windows CI flake. Start each test
    // from a known queue mode.
    await sv.library.put('shuffle', false);
    await sv.library.put('repeat', 0);
    p.queueModel.setShuffle(false);
    p.queueModel.repeat = q.RepeatMode.off;
    sv.settings.autoplay = false;
    sv.settings.normalizeVolume = false;
    sv.settings.verifyStreams = false;
    sv.settings.crossfadeSeconds = 0;
    fakeAudio.durationFor = (uri) => uri.contains('qaBBBBBBBB2')
        ? const Duration(seconds: 180)
        : const Duration(seconds: 200);
  });
  tearDown(() async {
    for (final g in gates.values) {
      if (!g.isCompleted) g.complete();
    }
    await p.stop();
  });

  Future<void> until(bool Function() ok, {int ms = 8000, String? what}) async {
    final end = DateTime.now().add(Duration(milliseconds: ms));
    while (!ok()) {
      if (DateTime.now().isAfter(end)) {
        fail(
          'timed out${what == null ? '' : ' waiting for $what'}; '
          'current=${p.current.value?.id} playing=${p.playing} '
          'loading=${p.loading.value} wantPlaying=${p.wantPlaying}',
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
  }

  bool anyPlaying() => fakeAudio.players.values.any((x) => x.playing);
  bool playingId(String id) => fakeAudio.players.values.any(
    (x) => x.playing && (x.uri?.contains('/$id/') ?? false),
  );

  test('tap a slow song: old stops at once, clock/position/duration are the new song\'s and frozen, pause during fetch holds it', () async {
    await p.playItems([s('qaAAAAAAAA1')]);
    await until(() => playingId('qaAAAAAAAA1'));
    await p.seek(const Duration(seconds: 30));
    await until(() => playingId('qaAAAAAAAA1'));

    gates['qaBBBBBBBB2'] = Completer<void>();
    final tap = p.playItems([s('qaBBBBBBBB2', sec: 180)]);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(p.current.value!.id, 'qaBBBBBBBB2');
    expect(p.loading.value, isTrue);
    expect(
      anyPlaying(),
      isFalse,
      reason: 'old song stops the moment another is tapped',
    );
    expect(p.clock.nowMs, lessThan(1000));
    expect(p.position, lessThan(const Duration(seconds: 1)));
    expect(
      p.duration,
      const Duration(seconds: 180),
      reason: 'not the old deck\'s 200 s',
    );
    expect(
      p.playbackState.value.playing,
      isTrue,
      reason: 'intent: it will play',
    );
    expect(
      p.playbackState.value.updatePosition,
      lessThan(const Duration(seconds: 1)),
    );
    expect(
      p.playbackState.value.speed,
      0,
      reason: 'no fake progress on the lock screen',
    );
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(p.clock.nowMs, lessThan(1000), reason: 'clock frozen during load');

    // Play during the fetch must not resume the old song.
    await p.play();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(anyPlaying(), isFalse);
    expect(p.loading.value, isTrue);

    // Pause during the fetch: loads paused, does not start anyway.
    await p.pause();
    expect(p.playbackState.value.playing, isFalse);
    gates['qaBBBBBBBB2']!.complete();
    await tap;
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(p.current.value!.id, 'qaBBBBBBBB2');
    expect(p.loading.value, isFalse);
    expect(anyPlaying(), isFalse, reason: 'paused during fetch stays paused');
    expect(p.playing, isFalse);

    await p.play();
    await until(() => playingId('qaBBBBBBBB2'));
  });

  test(
    'latest tap wins: a slower earlier tap never replaces the newer song',
    () async {
      await p.playItems([s('qaAAAAAAAA1')]);
      gates['qaBBBBBBBB2'] = Completer<void>();
      gates['qaCCCCCCCC3'] = Completer<void>();
      final tapB = p.playItems([s('qaBBBBBBBB2', sec: 180)]);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final tapC = p.playItems([s('qaCCCCCCCC3')]);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(p.current.value!.id, 'qaCCCCCCCC3');
      gates['qaCCCCCCCC3']!.complete();
      await tapC;
      await until(() => playingId('qaCCCCCCCC3'));
      gates['qaBBBBBBBB2']!.complete();
      await tapB;
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(p.current.value!.id, 'qaCCCCCCCC3');
      expect(playingId('qaCCCCCCCC3'), isTrue);
      expect(p.loading.value, isFalse);
    },
  );

  test('stop during the fetch: loading clears and nothing starts when the answer lands', () async {
    await p.playItems([s('qaAAAAAAAA1')]);
    gates['qaBBBBBBBB2'] = Completer<void>();
    final tap = p.playItems([s('qaBBBBBBBB2', sec: 180)]);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(p.loading.value, isTrue);
    await p.stop();
    expect(
      p.loading.value,
      isFalse,
      reason: 'not stuck on "loading" after Stop',
    );
    gates['qaBBBBBBBB2']!.complete();
    await tap;
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(anyPlaying(), isFalse);
    expect(p.loading.value, isFalse);
  });

  group('download writer guards', () {
    late HttpServer server;
    late Directory dir;
    tearDown(() async {
      await server.close(force: true);
      await dir.delete(recursive: true);
    });

    Future<File> out() async {
      dir = await Directory.systemTemp.createTemp('byte_qa_dl_');
      return File('${dir.path}/song.m4a.part');
    }

    // flutter_test mocks HttpClient (400 for everything); run these with
    // a real client against a real local server.
    Future<T> realHttp<T>(Future<T> Function() body) => HttpOverrides.runZoned(
      body,
      createHttpClient: _RealHttp().createHttpClient,
    );

    test('an empty 206 chunk fails instead of looping forever', () async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) {
        req.response.statusCode = 206;
        req.response.contentLength = 0;
        req.response.close();
      });
      final f = await out();
      await expectLater(
        realHttp(
          () => fetchToFile(
            Uri.parse('http://127.0.0.1:${server.port}/x'),
            f,
            1000,
            null,
            (_) {},
          ),
        ).timeout(const Duration(seconds: 5)),
        throwsA(isA<HttpException>()),
      );
    });

    test('progress never goes past 1 when contentLength lies', () async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) {
        req.response.statusCode = 200;
        req.response.add(List.filled(100, 7));
        req.response.close();
      });
      final f = await out();
      final seen = <double>[];
      await realHttp(
        () => fetchToFile(
          Uri.parse('http://127.0.0.1:${server.port}/x'),
          f,
          10,
          null,
          seen.add,
        ),
      );
      expect(seen, isNotEmpty);
      expect(seen.every((v) => v >= 0 && v <= 1), isTrue);
      expect(seen.last, 1.0);
      expect(await f.length(), 100);
    });
  });

  test('playing song publishes stream info and clears loading (no forever Loading stream)', () async {
    await p.playItems([s('qaAAAAAAAA1')]);
    await until(() => playingId('qaAAAAAAAA1'));
    expect(p.loading.value, isFalse);
    expect(
      p.currentStream.value,
      isNotNull,
      reason: 'stream info published once playing',
    );
    // change song: stream info must follow the new song, not stay stale/null
    await p.playItems([s('qaCCCCCCCC3')]);
    await until(() => playingId('qaCCCCCCCC3'));
    expect(p.loading.value, isFalse);
    expect(p.currentStream.value, isNotNull);
    expect(p.currentStream.value!.url, contains('qaCCCCCCCC3'));
  });

  test(
    '2.0.7: next song actually switches audio and position resets to 0',
    () async {
      await p.playItems([s('qaAAAAAAAA1'), s('qaBBBBBBBB2', sec: 180)]);
      await until(() => playingId('qaAAAAAAAA1'));
      await p.seek(const Duration(seconds: 33));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await p.skipToNext();
      await until(() => playingId('qaBBBBBBBB2'));
      expect(
        playingId('qaAAAAAAAA1'),
        isFalse,
        reason: 'old deck must not keep sounding',
      );
      expect(p.current.value!.id, 'qaBBBBBBBB2');
      expect(
        p.position,
        lessThan(const Duration(seconds: 3)),
        reason: 'no 0:33 carry-over',
      );
      expect(p.clock.nowMs, lessThan(3000));
      expect(p.duration, const Duration(seconds: 180));
      expect(p.loading.value, isFalse);
    },
  );

  // Apu: "ek gaana khatam hone ke baad chalna band ho jata hai" — one
  // song after another must keep playing until paused, lock screen too.
  group('autoplay-next on completion', () {
    setUp(() {
      p.autoAdvanceGap = Duration.zero;
      fakeAudio.durationFor = (_) => const Duration(milliseconds: 1200);
    });

    test(
      'queue continues by itself: song 1 ends, 2 and 3 play without a tap',
      () async {
        await p.playItems([
          s('qaAAAAAAAA1', sec: 2),
          s('qaBBBBBBBB2', sec: 2),
          s('qaCCCCCCCC3', sec: 2),
        ]);
        await until(() => playingId('qaAAAAAAAA1'));
        await until(
          () =>
              p.current.value?.id == 'qaBBBBBBBB2' && playingId('qaBBBBBBBB2'),
          ms: 15000,
        );
        // lock screen / media session follows the automatic advance
        expect(p.mediaItem.value?.id, 'qaBBBBBBBB2');
        expect(p.playbackState.value.playing, isTrue);
        expect(
          p.playbackState.value.controls,
          contains(MediaControl.skipToNext),
        );
        expect(p.playbackState.value.controls, contains(MediaControl.pause));
        await until(
          () =>
              p.current.value?.id == 'qaCCCCCCCC3' && playingId('qaCCCCCCCC3'),
          ms: 15000,
        );
        expect(p.playing, isTrue);
      },
      timeout: const Timeout(Duration(seconds: 60)),
    );

    test('repeat-all wraps to the first song and keeps playing', () async {
      p.queueModel.repeat = q.RepeatMode.all;
      addTearDown(() => p.queueModel.repeat = q.RepeatMode.off);
      await p.playItems([
        s('qaAAAAAAAA1', sec: 2),
        s('qaBBBBBBBB2', sec: 2),
      ], start: 1);
      await until(() => playingId('qaBBBBBBBB2'));
      await until(
        () => p.current.value?.id == 'qaAAAAAAAA1' && playingId('qaAAAAAAAA1'),
        ms: 15000,
      );
      expect(p.playing, isTrue);
    }, timeout: const Timeout(Duration(seconds: 60)));

    test(
      'repeat-one replays the same song; pause then really stops it',
      () async {
        p.queueModel.repeat = q.RepeatMode.one;
        addTearDown(() => p.queueModel.repeat = q.RepeatMode.off);
        await p.playItems([s('qaAAAAAAAA1', sec: 2), s('qaBBBBBBBB2', sec: 2)]);
        await until(() => playingId('qaAAAAAAAA1'));
        await Future<void>.delayed(
          const Duration(milliseconds: 2600),
        ); // past one full play
        expect(p.current.value?.id, 'qaAAAAAAAA1', reason: 'repeat-one stays');
        expect(
          playingId('qaAAAAAAAA1'),
          isTrue,
          reason: 'and is sounding again',
        );
        await p.pause();
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(p.playing, isFalse);
        expect(playingId('qaAAAAAAAA1'), isFalse);
      },
      timeout: const Timeout(Duration(seconds: 60)),
    );

    test('foreground auto-advance: dropped play() of next song still sounds '
        '(thumbnail showed, silence bug)', () async {
      // Song 2's first two play() calls vanish silently, like web/iOS.
      fakeAudio.dropPlayTimes = (uri) => uri.contains('qaBBBBBBBB2') ? 2 : 0;
      addTearDown(() => fakeAudio.dropPlayTimes = (_) => 0);
      await p.playItems([
        s('qaAAAAAAAA1', sec: 2),
        s('qaBBBBBBBB2', sec: 30),
        s('qaCCCCCCCC3', sec: 30),
      ]);
      await until(() => playingId('qaAAAAAAAA1'));
      await until(() => p.current.value?.id == 'qaBBBBBBBB2', ms: 15000);
      // Metadata/thumbnail already moved; audio must follow by itself.
      await until(() => playingId('qaBBBBBBBB2'), ms: 15000);
      expect(p.playing, isTrue);
    }, timeout: const Timeout(Duration(seconds: 60)));

    test('shuffle queue still advances on completion', () async {
      await p.playItems([
        s('qaAAAAAAAA1', sec: 2),
        s('qaBBBBBBBB2', sec: 2),
        s('qaCCCCCCCC3', sec: 2),
      ], shuffle: true);
      await until(() => p.playing);
      final first = p.current.value!.id;
      await until(() => p.current.value?.id != first && p.playing, ms: 15000);
      expect(playingId(p.current.value!.id), isTrue);
    }, timeout: const Timeout(Duration(seconds: 60)));
  });

  group('web lock screen (iPhone Safari background)', () {
    setUp(() {
      p.webLockMode = true;
      p.pageHidden = () => true; // lock screen
      p.autoAdvanceGap = const Duration(milliseconds: 2500); // the usual gap
      fakeAudio.durationFor = (_) => const Duration(milliseconds: 1200);
    });

    test(
      'hidden auto-advance: no gap, next song on the SAME deck, keeps playing',
      () async {
        // Long fake songs, driven to their ends by seek: under Windows
        // CI / full-suite parallel load, short real-time songs (1.2 s /
        // 8 s) could finish — or the whole hand-off could be starved —
        // before the poll ever observed them playing, timing the test
        // out even though the hand-off worked. Seeking to near the end
        // still exercises the real completion -> auto-advance path.
        fakeAudio.durationFor = (_) => const Duration(seconds: 60);
        await p.playItems([
          s('qaAAAAAAAA1', sec: 60),
          s('qaBBBBBBBB2', sec: 60),
          s('qaCCCCCCCC3', sec: 60),
        ]);
        await until(() => playingId('qaAAAAAAAA1'), what: 'song A playing');
        final deck = p.activePlayer;
        expect(p.wantPlaying, isTrue);
        await p.seek(const Duration(milliseconds: 59500));
        // Hand-off must beat the 2.5 s gap: in the background that gap
        // is where iOS suspended the page and playback died.
        await until(
          () =>
              p.current.value?.id == 'qaBBBBBBBB2' && playingId('qaBBBBBBBB2'),
          ms: 20000,
          what: 'hidden auto-advance to song B',
        );
        expect(
          identical(p.activePlayer, deck),
          isTrue,
          reason: 'same audio element iOS already unlocked',
        );
        expect(p.mediaItem.value?.id, 'qaBBBBBBBB2');
        expect(p.playbackState.value.playing, isTrue);
        expect(
          p.playbackState.value.speed,
          greaterThan(0),
          reason: 'speed 0 reads as paused to iOS',
        );
        await p.seek(const Duration(milliseconds: 59500));
        await until(
          () =>
              p.current.value?.id == 'qaCCCCCCCC3' && playingId('qaCCCCCCCC3'),
          ms: 20000,
          what: 'hidden auto-advance to song C',
        );
      },
      timeout: const Timeout(Duration(seconds: 60)),
    );

    test(
      'auto-advance: old song pauses the moment UI switches (19:15 bug)',
      () async {
        fakeAudio.durationFor = (_) => const Duration(seconds: 60);
        gates['qaBBBBBBBB2'] = Completer<void>();
        await p.playItems([s('qaAAAAAAAA1', sec: 60), s('qaBBBBBBBB2', sec: 60)]);
        await until(() => playingId('qaAAAAAAAA1'), what: 'song A playing');
        await p.seek(const Duration(milliseconds: 59500));
        await until(
          () => p.current.value?.id == 'qaBBBBBBBB2' && p.loading.value,
          ms: 20000,
          what: 'UI switched to B while its link is gated',
        );
        // Title/lyrics are B now: A must already be silent, not sounding
        // under B while B's link fetches.
        expect(playingId('qaAAAAAAAA1'), isFalse);
        gates['qaBBBBBBBB2']!.complete();
        await until(
          () => playingId('qaBBBBBBBB2'),
          ms: 20000,
          what: 'song B sounding after fetch',
        );
      },
      timeout: const Timeout(Duration(seconds: 60)),
    );

    test('healthy web playback with sparse events is never pause-nudged '
        '(ruk ruk ke chal raha hai stutter)', () async {
      // just_audio_web emits no timeupdate playback events: event
      // position freezes while the song sounds fine. The bridge
      // element state is the truth and says not-paused, advancing.
      fakeAudio.sparseEvents = true;
      addTearDown(() => fakeAudio.sparseEvents = false);
      final t0 = DateTime.now();
      p.webAudioState = () => (
        posMs: DateTime.now().difference(t0).inMilliseconds,
        paused: false,
        readyState: 4,
        src: '',
      );
      addTearDown(() => p.webAudioState = () => null);
      fakeAudio.durationFor = (_) => const Duration(seconds: 200);
      await p.playItems([s('qaAAAAAAAA1'), s('qaBBBBBBBB2')]);
      await until(() => playingId('qaAAAAAAAA1'));
      final pausesAtStart = fakeAudio.allPlayers.fold<int>(
        0,
        (a, x) => a + x.pauseCount,
      );
      // Past the old 900 ms verify AND the 2.5 s watchdog, twice.
      await Future<void>.delayed(const Duration(milliseconds: 6000));
      final pausesNow = fakeAudio.allPlayers.fold<int>(
        0,
        (a, x) => a + x.pauseCount,
      );
      expect(
        pausesNow,
        pausesAtStart,
        reason: 'a sounding song must never be pause/play-nudged',
      );
      expect(playingId('qaAAAAAAAA1'), isTrue);
      expect(p.playing, isTrue);
    }, timeout: const Timeout(Duration(seconds: 60)));

    test(
      'media-session actions: next, pause, play, seekto from the lock screen',
      () async {
        fakeAudio.durationFor = (_) => const Duration(seconds: 200);
        await p.playItems([s('qaAAAAAAAA1'), s('qaBBBBBBBB2')]);
        await until(() => playingId('qaAAAAAAAA1'));
        p.handleMediaAction('nexttrack');
        await until(
          () =>
              p.current.value?.id == 'qaBBBBBBBB2' && playingId('qaBBBBBBBB2'),
        );
        p.handleMediaAction('pause');
        await until(() => !anyPlaying());
        expect(p.wantPlaying, isFalse);
        p.handleMediaAction('play');
        await until(() => playingId('qaBBBBBBBB2'));
        p.handleMediaAction('seekto', seekSeconds: 42);
        await until(() => p.position.inSeconds >= 41);
      },
      timeout: const Timeout(Duration(seconds: 60)),
    );

    test(
      'visible again: wanted-but-frozen playback resumes without a tap',
      () async {
        fakeAudio.durationFor = (_) => const Duration(seconds: 200);
        await p.playItems([s('qaAAAAAAAA1')]);
        await until(() => playingId('qaAAAAAAAA1'));
        await p.activePlayer.pause(); // iOS froze it; listener never paused
        await until(() => !anyPlaying());
        expect(p.wantPlaying, isTrue);
        p.handleMediaAction('visible');
        await until(() => playingId('qaAAAAAAAA1'));
        // But a hand pause stays paused on return.
        await p.pause();
        await until(() => !anyPlaying());
        p.handleMediaAction('visible');
        await Future<void>.delayed(const Duration(milliseconds: 400));
        expect(anyPlaying(), isFalse);
      },
      timeout: const Timeout(Duration(seconds: 60)),
    );

    test('lock screen state sync: playing shows playing, pause shows paused, play resumes', () async {
      fakeAudio.durationFor = (_) => const Duration(seconds: 200);
      await p.playItems([s('qaAAAAAAAA1')]);
      await until(() => playingId('qaAAAAAAAA1'));
      expect(
        p.lockPlaying,
        isTrue,
        reason: 'song playing -> lock shows playing',
      );
      p.handleMediaAction('pause'); // lock-screen pause button
      await until(() => !anyPlaying());
      expect(p.lockPlaying, isFalse, reason: 'paused -> lock shows paused');
      p.handleMediaAction('play'); // lock-screen play button
      await until(() => playingId('qaAAAAAAAA1'));
      expect(p.lockPlaying, isTrue);
      await p.pause(); // in-app pause syncs too
      expect(p.lockPlaying, isFalse);
    }, timeout: const Timeout(Duration(seconds: 60)));

    test(
      'hidden advance 1->2->3 distinct, repeat off (no first-song repeat)',
      () async {
        p.queueModel.repeat = q.RepeatMode.off;
        p.queueModel.setShuffle(false);
        // Long songs + seek to the end (see hidden auto-advance test):
        // short real-time songs flake under Windows CI parallel load.
        fakeAudio.durationFor = (_) => const Duration(seconds: 60);
        await p.playItems([
          s('qaAAAAAAAA1', sec: 60),
          s('qaBBBBBBBB2', sec: 60),
          s('qaCCCCCCCC3', sec: 60),
        ]);
        final seen = <String>[];
        await until(() => playingId('qaAAAAAAAA1'), what: 'song 1 playing');
        seen.add(p.current.value!.id);
        await p.seek(const Duration(milliseconds: 59500));
        await until(
          () =>
              p.current.value?.id == 'qaBBBBBBBB2' && playingId('qaBBBBBBBB2'),
          ms: 20000,
          what: 'hidden advance to song 2',
        );
        seen.add(p.current.value!.id);
        await p.seek(const Duration(milliseconds: 59500));
        await until(
          () =>
              p.current.value?.id == 'qaCCCCCCCC3' && playingId('qaCCCCCCCC3'),
          ms: 20000,
          what: 'hidden advance to song 3',
        );
        seen.add(p.current.value!.id);
        expect(seen, ['qaAAAAAAAA1', 'qaBBBBBBBB2', 'qaCCCCCCCC3']);
        expect(p.queueModel.position, 2);
      },
      timeout: const Timeout(Duration(seconds: 60)),
    );

    test('hidden advance skips a duplicate of the ended song', () async {
      p.queueModel.repeat = q.RepeatMode.off;
      p.queueModel.setShuffle(false);
      fakeAudio.durationFor = (_) => const Duration(seconds: 60);
      await p.playItems([
        s('qaAAAAAAAA1', sec: 60),
        s('qaAAAAAAAA1', sec: 60), // duplicate next (queue/radio refill)
        s('qaBBBBBBBB2', sec: 60),
      ]);
      await until(() => playingId('qaAAAAAAAA1'), what: 'song A playing');
      await p.seek(const Duration(milliseconds: 59500));
      // Must land on the distinct second song, not replay the first.
      await until(
        () => p.current.value?.id == 'qaBBBBBBBB2' && playingId('qaBBBBBBBB2'),
        ms: 20000,
        what: 'hidden advance past duplicate to song B',
      );
      expect(p.queueModel.position, 2);
    }, timeout: const Timeout(Duration(seconds: 60)));

    test('element ended action advances once (JS bridge backup)', () async {
      fakeAudio.durationFor = (_) => const Duration(seconds: 200);
      await p.playItems([s('qaAAAAAAAA1'), s('qaBBBBBBBB2')]);
      await until(() => playingId('qaAAAAAAAA1'));
      p.handleMediaAction('ended');
      await until(
        () => p.current.value?.id == 'qaBBBBBBBB2' && playingId('qaBBBBBBBB2'),
      );
      // A second stray ended for the same load must not skip again.
      p.handleMediaAction('ended');
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(p.current.value?.id, 'qaBBBBBBBB2');
    }, timeout: const Timeout(Duration(seconds: 60)));

    test(
      'going hidden prefetches link only, no second deck loaded (2.0.22)',
      () async {
        fakeAudio.durationFor = (_) => const Duration(seconds: 200);
        await p.playItems([s('qaAAAAAAAA1'), s('qaBBBBBBBB2')]);
        await until(() => playingId('qaAAAAAAAA1'));
        p.handleMediaAction('hidden');
        await Future<void>.delayed(const Duration(milliseconds: 600));
        expect(
          fakeAudio.players.values.any(
            (x) => x.uri?.contains('/qaBBBBBBBB2/') ?? false,
          ),
          isFalse,
        );
        expect(p.current.value?.id, 'qaAAAAAAAA1');
        expect(playingId('qaAAAAAAAA1'), isTrue);
      },
      timeout: const Timeout(Duration(seconds: 60)),
    );
  });
}
