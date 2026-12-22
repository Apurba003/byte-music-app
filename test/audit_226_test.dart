// Byte 2.0.26 (Apu): web app har 5 sec apne aap refresh — page reload
// nahi, state asal audio element se sync. Stale UI audio ke hisaab se
// sahi ho, playing song restart/skip na ho, position accurate rahe.
import 'package:byte/core/models.dart';
import 'package:byte/data/cloud_sync.dart';
import 'package:byte/player/byte_handler.dart';
import 'package:byte/player/queue.dart' as q;
import 'package:byte/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'helpers.dart';

Item s(String id, String title) => Item(
      kind: ItemKind.song,
      id: id,
      title: title,
      artists: const [ArtistRef('Arijit Singh')],
      durationSec: 200,
    );

void main() {
  late Services sv;
  late ByteAudioHandler p;
  setUp(() async {
    sv = await makeServices();
    p = sv.player;
    p.webLockMode = true;
    p.pageHidden = () => false;
    p.queueModel.setShuffle(false);
    p.queueModel.repeat = q.RepeatMode.off;
    sv.settings.autoplay = false;
    sv.settings.normalizeVolume = false;
    sv.settings.verifyStreams = false;
    fakeAudio.durationFor = (_) => const Duration(seconds: 200);
    p.webSilenceAll = () {};
    p.retryBackoff = (_) => Duration.zero;
    p.maxAttempts = 3;
  });
  tearDown(() async => p.stop());

  Future<void> until(bool Function() ok, String what) async {
    final end = DateTime.now().add(const Duration(seconds: 15));
    while (!ok()) {
      if (DateTime.now().isAfter(end)) fail('timeout $what');
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
  }

  bool sounding(String part) => fakeAudio.players.values
      .any((x) => x.playing && (x.uri?.contains(part) ?? false));
  int loadCount() =>
      fakeAudio.allPlayers.fold(0, (a, x) => a + x.loads.length);
  int pauseCount() =>
      fakeAudio.allPlayers.fold(0, (a, x) => a + x.pauseCount);

  test('5s tick: stale UI audio ke hisaab se sahi, restart nahi', () async {
    final a = s('vidAAAAAAA1', 'Kesariya');
    final b = s('vidBBBBBBB2', 'Tum Hi Ho');
    await p.playItems([a, b]);
    await until(() => sounding('/vidAAAAAAA1/'), 'first sounds');
    // Element asal mein A baja raha hai 42s par; UI stale B par atka hai.
    final deckUri = fakeAudio.players.values.firstWhere((x) => x.playing).uri!;
    p.webAudioState = () => (
          posMs: 42000,
          paused: false,
          readyState: 4,
          src: deckUri,
        );
    p.queueModel.jumpTo(1);
    p.current.value = b;
    final loads = loadCount();
    final pauses = pauseCount();
    // Koi manual refresh nahi: 5-second tick khud sahi kare.
    await until(() => p.current.value?.id == 'vidAAAAAAA1', 'UI corrected');
    expect(p.queueModel.position, 0);
    expect(p.mediaItem.value?.id, 'vidAAAAAAA1');
    expect(p.clock.nowMs, inInclusiveRange(42000, 45000),
        reason: 'position element se accurate');
    expect(p.playbackState.value.playing, isTrue);
    expect(sounding('/vidAAAAAAA1/'), isTrue, reason: 'gaana bajta rahe');
    expect(loadCount(), loads, reason: 'restart/reload nahi');
    expect(pauseCount(), pauses, reason: 'pause nahi laga');
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('audio sahi: sirf UI refresh, position accurate, skip nahi', () async {
    final a = s('vidAAAAAAA1', 'Kesariya');
    final b = s('vidBBBBBBB2', 'Tum Hi Ho');
    await p.playItems([a, b]);
    await until(() => sounding('/vidAAAAAAA1/'), 'first sounds');
    final deckUri = fakeAudio.players.values.firstWhere((x) => x.playing).uri!;
    // Asal pause, clock peeche atka hai, element 65s par paused hai.
    await p.pause();
    p.clock.set(10000, playing: true, hard: true);
    p.webAudioState = () => (
          posMs: 65000,
          paused: true,
          readyState: 4,
          src: deckUri,
        );
    final loads = loadCount();
    p.refreshNowState();
    expect(p.current.value?.id, 'vidAAAAAAA1', reason: 'skip nahi');
    expect(p.clock.nowMs, 65000, reason: 'position accurate');
    expect(p.clock.playing, isFalse);
    expect(p.playbackState.value.playing, isFalse,
        reason: 'play/pause element se sync');
    expect(p.playbackState.value.updatePosition,
        const Duration(milliseconds: 65000));
    expect(loadCount(), loads, reason: 'restart nahi');
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('loading ke time refresh UI ko purane gaane par nahi le jata',
      () async {
    final a = s('vidAAAAAAA1', 'Kesariya');
    final b = s('vidBBBBBBB2', 'Tum Hi Ho');
    await p.playItems([a, b]);
    await until(() => sounding('/vidAAAAAAA1/'), 'first sounds');
    // Naya gaana load ho raha hai: UI B par hai, element abhi A par hai.
    final deckUri = fakeAudio.players.values.firstWhere((x) => x.playing).uri!;
    p.webAudioState = () => (
          posMs: 5000,
          paused: false,
          readyState: 4,
          src: deckUri,
        );
    p.queueModel.jumpTo(1);
    p.current.value = b;
    p.loading.value = true;
    p.refreshNowState();
    expect(p.current.value?.id, 'vidBBBBBBB2',
        reason: 'loading mein refresh haath nahi lagata (2.0.24 skip bug)');
    p.loading.value = false;
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('playing state stable: 5s ticks par icon flip nahi', () async {
    final a = s('vidAAAAAAA1', 'Kesariya');
    final b = s('vidBBBBBBB2', 'Tum Hi Ho');
    await p.playItems([a, b]);
    await until(() => sounding('/vidAAAAAAA1/'), 'first sounds');
    // Element pal-bhar paused report kare (buffering/system) phir bhi
    // intent playing hai: state 'playing' hi rahe, flip na ho.
    // Position from real elapsed time, not per-call increments: on a
    // slow CI runner the calls arrive late and a per-call position
    // drifts seconds behind real time, defeating the push dedupe
    // (flaky mediaPushCount, Windows shard 2026-12-22).
    final t0 = DateTime.now();
    int pos() => 56000 + DateTime.now().difference(t0).inMilliseconds;
    final deckUri = fakeAudio.players.values.firstWhere((x) => x.playing).uri!;
    p.webAudioState = () => (
          posMs: pos(),
          paused: (pos() ~/ 1000).isEven,
          readyState: 4,
          src: deckUri,
        );
    final seen = <bool>[];
    final sub = p.playbackState.listen((st) => seen.add(st.playing));
    final pushes = p.mediaPushCount;
    final pauses = pauseCount();
    // Ek poora 5-second refresh cycle + margin.
    await Future<void>.delayed(const Duration(seconds: 6));
    await sub.cancel();
    expect(seen, isNotEmpty);
    expect(seen.every((e) => e), isTrue,
        reason: 'playbackState kabhi paused flip nahi hona chahiye: $seen');
    expect(p.playbackState.value.playing, isTrue);
    expect(p.current.value?.id, 'vidAAAAAAA1');
    expect(pauseCount(), pauses, reason: 'watchdog pause/play cycle nahi');
    expect(p.mediaPushCount - pushes, lessThanOrEqualTo(2),
        reason: 'duplicate media-session push band');
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('remote now-playing poll 5 second ka hai', () {
    expect(CloudSync.nowPollEvery, const Duration(seconds: 5));
  });
}
