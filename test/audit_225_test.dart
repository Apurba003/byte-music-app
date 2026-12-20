// Byte 2.0.25: gana khatam, dusra song nahi, sab skip (Apu 20 Dec).
// Natural end ke baad element paused hota hai aur currentSrc purane
// gaane par atka reh sakta hai jab tak play() na ho. Verify ne use
// load-fail maana, retry bhi fail, phir skip — har next song par wahi,
// poori queue skip. Paused element purana gaana baja nahi raha; play
// ke baad wala check hi asal guard hai. Aur load sach mein fail ho toh
// ek retry ke baad wahi gaane par ruko, queue skip mat karo.
import 'package:byte/core/models.dart';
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
    p.maxAttempts = 3; // web cap (kIsWeb false in tests)
    p.webAudioState = () {
      if (fakeAudio.players.isEmpty) return null;
      final deck = fakeAudio.players.values.first;
      return (
        posMs: 0,
        paused: !deck.playing,
        readyState: 4,
        src: deck.uri ?? '',
      );
    };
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

  test('natural end: paused element currentSrc lag does not skip queue',
      () async {
    await p.playItems([
      s('vidAAAAAAA1', 'Kesariya'),
      s('vidBBBBBBB2', 'Tum Hi Ho'),
      s('vidCCCCCCC3', 'Raataan Lambiyan'),
      s('vidDDDDDDD4', 'Pasoori'),
    ]);
    await until(() => sounding('/vidAAAAAAA1/'), 'first');
    // iPhone shape after natural end: element ended/paused, currentSrc
    // still reports the previous file until the new play() lands.
    var lagging = true;
    p.webAudioState = () {
      if (lagging && p.current.value?.id != 'vidAAAAAAA1') {
        return (
          posMs: 200000,
          paused: true,
          readyState: 4,
          src: 'https://media.example/vidAAAAAAA1/140?expire=1',
        );
      }
      if (fakeAudio.players.isEmpty) return null;
      final deck = fakeAudio.players.values.first;
      return (
        posMs: 0,
        paused: !deck.playing,
        readyState: 4,
        src: deck.uri ?? '',
      );
    };
    await p.seek(const Duration(milliseconds: 199500));
    await until(() => p.current.value?.id == 'vidBBBBBBB2', 'advance once');
    // Give verify/retry/skip machinery time to (wrongly) skip ahead.
    await Future<void>.delayed(const Duration(seconds: 22));
    expect(p.current.value?.id, 'vidBBBBBBB2',
        reason: 'dusra song skip nahi hona chahiye, sab skip bug');
    lagging = false;
    await until(() => sounding('/vidBBBBBBB2/'), 'second sounds');
    // Natural end again -> third, exactly once.
    await p.seek(const Duration(milliseconds: 199500));
    await until(() => sounding('/vidCCCCCCC3/'), 'third sounds');
    expect(p.current.value?.id, 'vidCCCCCCC3');
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('duplicate ended events advance exactly once', () async {
    await p.playItems([
      s('vidAAAAAAA1', 'Kesariya'),
      s('vidBBBBBBB2', 'Tum Hi Ho'),
      s('vidCCCCCCC3', 'Raataan Lambiyan'),
    ]);
    await until(() => sounding('/vidAAAAAAA1/'), 'first');
    await p.seek(const Duration(milliseconds: 199500));
    p.handleMediaAction('ended');
    p.handleMediaAction('ended');
    await until(() => sounding('/vidBBBBBBB2/'), 'second sounds');
    await Future<void>.delayed(const Duration(seconds: 2));
    expect(p.current.value?.id, 'vidBBBBBBB2',
        reason: 'ended exactly once advance kare');
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('next load truly fails: one retry, stay on that song, no queue skip',
      () async {
    await p.playItems([
      s('vidAAAAAAA1', 'Kesariya'),
      s('vidBBBBBBB2', 'Tum Hi Ho'),
      s('vidCCCCCCC3', 'Raataan Lambiyan'),
      s('vidDDDDDDD4', 'Pasoori'),
    ]);
    await until(() => sounding('/vidAAAAAAA1/'), 'first');
    // Element stuck SOUNDING previous file: verify must fail B, retry
    // once, then STOP on B paused/error — never skip C, D...
    p.webAudioState = () => (
          posMs: 199000,
          paused: false,
          readyState: 4,
          src: 'https://media.example/vidAAAAAAA1/140?expire=1',
        );
    await p.seek(const Duration(milliseconds: 199500));
    await until(() => p.current.value?.id == 'vidBBBBBBB2', 'advance to B');
    await until(
        () => p.error.value != null || p.current.value?.id != 'vidBBBBBBB2',
        'error or skip');
    await Future<void>.delayed(const Duration(seconds: 3));
    expect(p.current.value?.id, 'vidBBBBBBB2',
        reason: 'fail par wahi gaane par ruko, queue skip mat karo');
    expect(p.error.value, isNotNull, reason: 'error dikhe, chup skip nahi');
    expect(p.lockPlaying, isFalse, reason: 'lock screen paused dikhe');
  }, timeout: const Timeout(Duration(seconds: 90)));

  test('matrix: manual next, repeat-one, lock pause/play', () async {
    await p.playItems([
      s('vidAAAAAAA1', 'Kesariya'),
      s('vidBBBBBBB2', 'Tum Hi Ho'),
      s('vidCCCCCCC3', 'Raataan Lambiyan'),
    ]);
    await until(() => sounding('/vidAAAAAAA1/'), 'first');
    await p.skipToNext();
    await until(() => sounding('/vidBBBBBBB2/'), 'manual next');
    p.handleMediaAction('pause');
    await until(() => !p.lockPlaying, 'lock paused');
    p.handleMediaAction('play');
    await until(() => p.lockPlaying, 'lock playing');
    p.queueModel.repeat = q.RepeatMode.one;
    await p.seek(const Duration(milliseconds: 199500));
    await Future<void>.delayed(const Duration(seconds: 2));
    expect(p.current.value?.id, 'vidBBBBBBB2', reason: 'repeat-one wahi gaana');
    p.queueModel.repeat = q.RepeatMode.off;
    p.handleMediaAction('nexttrack');
    await until(() => sounding('/vidCCCCCCC3/'), 'lock next');
  }, timeout: const Timeout(Duration(seconds: 60)));
}
