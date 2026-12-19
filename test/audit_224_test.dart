// Byte 2.0.24: next thumbnail/lyrics, previous song still sounding.
// Advance must silence synchronously BEFORE UI switch and verify the
// element left the previous file; 3 songs in a row, distinct.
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
  var silences = 0;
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
    silences = 0;
    p.webSilenceAll = () => silences++;
    // Element truth: whatever the fake deck loaded, paused = !playing.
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
    final end = DateTime.now().add(const Duration(seconds: 10));
    while (!ok()) {
      if (DateTime.now().isAfter(end)) fail('timeout $what');
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
  }

  bool sounding(String part) => fakeAudio.players.values
      .any((x) => x.playing && (x.uri?.contains(part) ?? false));

  test('web: ended silences old, next distinct sounds, 3 in a row', () async {
    await p.playItems([
      s('vidAAAAAAA1', 'Kesariya'),
      s('vidBBBBBBB2', 'Tum Hi Ho'),
      s('vidCCCCCCC3', 'Raataan Lambiyan'),
    ]);
    await until(() => sounding('/vidAAAAAAA1/'), 'first');
    final before = silences;
    await p.seek(const Duration(milliseconds: 199500));
    await until(() => p.current.value?.id == 'vidBBBBBBB2', 'advance UI');
    expect(silences, greaterThan(before),
        reason: 'old element silenced on advance');
    await until(() => sounding('/vidBBBBBBB2/'), 'second sounds');
    expect(sounding('/vidAAAAAAA1/'), isFalse,
        reason: 'previous song never sounds under next title');
    await p.seek(const Duration(milliseconds: 199500));
    await until(() => sounding('/vidCCCCCCC3/'), 'third sounds');
    expect(sounding('/vidBBBBBBB2/'), isFalse);
    expect(p.current.value?.id, 'vidCCCCCCC3');
  });

  test('web: element stuck on previous file is silenced, not played',
      () async {
    await p.playItems(
        [s('vidAAAAAAA1', 'Kesariya'), s('vidBBBBBBB2', 'Tum Hi Ho')]);
    await until(() => sounding('/vidAAAAAAA1/'), 'first');
    // iPhone failure shape: element currentSrc never leaves song A.
    p.webAudioState = () => (
          posMs: 199000,
          paused: false,
          readyState: 4,
          src: 'https://media.example/vidAAAAAAA1/140?expire=1',
        );
    final before = silences;
    await p.skipToNext();
    await Future<void>.delayed(const Duration(seconds: 2));
    expect(silences, greaterThan(before),
        reason: 'stuck previous element silenced during verify/retry');
  }, timeout: const Timeout(Duration(seconds: 60)));
}
