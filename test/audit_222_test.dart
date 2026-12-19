// Byte 2.0.22: web single-element architecture. Crossfade/prepared
// deck disabled on web even when settings ask for them; ended is the
// only advance and lands on the next distinct song, 3 in a row.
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
    sv.settings.crossfadeSeconds = 10; // must be ignored on web
    sv.settings.preloadNext = true; // must not prepare a second deck
    fakeAudio.durationFor = (_) => const Duration(seconds: 200);
  });
  tearDown(() async => p.stop());

  Future<void> until(bool Function() ok, String what) async {
    final end = DateTime.now().add(const Duration(seconds: 10));
    while (!ok()) {
      if (DateTime.now().isAfter(end)) {
        fail('timeout $what current=${p.current.value?.id} '
            'uris=${fakeAudio.players.values.map((x) => '${x.uri}:${x.playing}').join(',')}');
      }
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
  }

  bool playingUri(String part) => fakeAudio.players.values
      .any((x) => x.playing && (x.uri?.contains(part) ?? false));
  int sounding() => fakeAudio.players.values.where((x) => x.playing).length;

  test('web: 3 songs ended->next distinct, no prepared/crossfade deck',
      () async {
    await p.playItems([
      s('vidAAAAAAA1', 'Kesariya'),
      s('vidBBBBBBB2', 'Tum Hi Ho'),
      s('vidCCCCCCC3', 'Raataan Lambiyan'),
    ]);
    final heard = <String>[];
    for (var i = 0; i < 3; i++) {
      await until(() => sounding() == 1 && p.current.value != null, 'song $i');
      heard.add(p.current.value!.id);
      expect(sounding(), 1, reason: 'exactly one element sounding');
      // Let ticks run near the end: crossfade would prepare/swap here.
      await p.seek(const Duration(seconds: 195));
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(p.current.value!.id, heard.last,
          reason: 'no crossfade advance before ended');
      expect(sounding(), 1);
      if (i < 2) {
        await p.seek(const Duration(milliseconds: 199500));
        await until(
            () => p.current.value?.id != heard.last && sounding() == 1, 'advance');
      }
    }
    expect(heard, ['vidAAAAAAA1', 'vidBBBBBBB2', 'vidCCCCCCC3']);
    expect(playingUri('/vidCCCCCCC3/'), isTrue);
    expect(playingUri('/vidAAAAAAA1/'), isFalse);
  });

  test('web: repeat-one repeats on purpose, next still moves on', () async {
    p.queueModel.repeat = q.RepeatMode.one;
    await p.playItems([s('vidAAAAAAA1', 'Kesariya'), s('vidBBBBBBB2', 'Tum Hi Ho')]);
    await until(() => playingUri('/vidAAAAAAA1/'), 'first');
    await p.seek(const Duration(milliseconds: 199500));
    await Future<void>.delayed(const Duration(milliseconds: 800));
    expect(p.current.value?.id, 'vidAAAAAAA1');
    await p.skipToNext();
    await until(() => p.current.value?.id == 'vidBBBBBBB2' && p.playing, 'next');
  });
}
