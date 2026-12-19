// Byte 2.0.21: Apu iPhone par 2.0.20 mein bhi pehla gaana repeat.
// Reproduction paths the earlier fixes missed:
//  1. Radio/queue next item is the SAME recording under a different
//     YouTube id + title variant ("Kesariya" -> "Kesariya (From
//     Brahmastra)"): id-dedupe passed it, catalogue matched the same
//     recording again, first song replayed.
//  2. Catalogue file ownership keyed host+path incl. quality suffix:
//     same file at another quality / another CDN host slipped through.
//  3. Same recording, different catalogue entry/file hash entirely
//     (live check: Kesariya has two entries, different hashes) —
//     only the catalogue match identity can catch it.
import 'package:byte/core/models.dart';
import 'package:byte/player/byte_handler.dart';
import 'package:byte/player/queue.dart' as q;
import 'package:byte/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers.dart';

Item s(String id, String title, {int sec = 200, String artist = 'Arijit Singh'}) =>
    Item(
      kind: ItemKind.song,
      id: id,
      title: title,
      artists: [ArtistRef(artist)],
      durationSec: sec,
    );

void main() {
  late Services sv;
  late ByteAudioHandler p;

  setUp(() async {
    sv = await makeServices();
    p = sv.player;
    await sv.library.put('shuffle', false);
    await sv.library.put('repeat', 0);
    p.queueModel.setShuffle(false);
    p.queueModel.repeat = q.RepeatMode.off;
    sv.settings.autoplay = false;
    sv.settings.normalizeVolume = false;
    sv.settings.verifyStreams = false;
    sv.settings.crossfadeSeconds = 0;
    p.autoAdvanceGap = Duration.zero;
    fakeAudio.durationFor = (_) => const Duration(seconds: 200);
  });

  tearDown(() async {
    ByteAudioHandler.webFallbackUrl = null;
    ByteAudioHandler.webPlayUrl = null;
    ByteAudioHandler.webPrefetch = null;
    ByteAudioHandler.webInvalidate = null;
    ByteAudioHandler.webMatchId = null;
    await p.stop();
  });

  Future<void> until(bool Function() ok, {String? what}) async {
    final end = DateTime.now().add(const Duration(seconds: 10));
    while (!ok()) {
      if (DateTime.now().isAfter(end)) {
        fail('timed out waiting for $what; current=${p.current.value?.id} '
            'playing=${p.playing} loading=${p.loading.value} '
            'uris=${fakeAudio.players.values.map((x) => '${x.uri}:${x.playing}').join(',')}');
      }
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
  }

  bool playingUri(String part) => fakeAudio.players.values
      .any((x) => x.playing && (x.uri?.contains(part) ?? false));

  test('auto-advance skips same recording under another id/title variant',
      () async {
    final a = s('vidAAAAAAA1', 'Kesariya');
    final same = s('vidBBBBBBB2', 'Kesariya (From "Brahmastra")');
    final b = s('vidCCCCCCC3', 'Tum Hi Ho');
    await p.playItems([a, same, b]);
    await until(() => playingUri('/vidAAAAAAA1/'), what: 'first playing');
    await p.seek(const Duration(milliseconds: 199500));
    await until(
      () => p.current.value?.id == 'vidCCCCCCC3' && playingUri('/vidCCCCCCC3/'),
      what: 'distinct third song, not same recording again',
    );
    expect(playingUri('/vidAAAAAAA1/'), isFalse);
    expect(playingUri('/vidBBBBBBB2/'), isFalse);
  });

  test('web: same catalogue file at another quality/host is not handed '
      'to a later song', () async {
    p.webLockMode = true;
    p.pageHidden = () => false;
    var researched = false;
    ByteAudioHandler.webPlayUrl = (id, quality) =>
        Uri.parse('https://proxy.example/$id');
    ByteAudioHandler.webInvalidate = (id) async {
      if (id == 'vidBBBBBBB2') researched = true;
    };
    ByteAudioHandler.webFallbackUrl = (it, quality) async {
      return switch (it.id) {
        'vidAAAAAAA1' => Uri.parse(
            'https://aac.saavncdn.com/871/abc123hash_160.mp4'),
        // Same recording file, other quality + other CDN host.
        'vidBBBBBBB2' => Uri.parse(researched
            ? 'https://aac.saavncdn.com/999/otherhash_160.mp4'
            : 'https://c.saavncdn.com/871/abc123hash_96.mp4'),
        _ => null,
      };
    };
    await p.playItems([
      s('vidAAAAAAA1', 'Kesariya'),
      s('vidBBBBBBB2', 'Tum Hi Ho'),
    ]);
    await until(() => playingUri('abc123hash'), what: 'first sounding');
    await p.skipToNext();
    await until(
      () => p.current.value?.id == 'vidBBBBBBB2' && playingUri('otherhash'),
      what: 'second song from its own file after re-search',
    );
    expect(playingUri('abc123hash'), isFalse);
  });

  test('web: same catalogue recording (different file) is not handed '
      'to a later, different song', () async {
    p.webLockMode = true;
    p.pageHidden = () => false;
    var researched = false;
    ByteAudioHandler.webPlayUrl = (id, quality) =>
        Uri.parse('https://proxy.example/$id');
    ByteAudioHandler.webInvalidate = (id) async {
      if (id == 'vidBBBBBBB2') researched = true;
    };
    // Catalogue match identity: both first resolve to recording R1,
    // even though the file hashes differ (two catalogue entries).
    ByteAudioHandler.webMatchId = (id) =>
        id == 'vidBBBBBBB2' && researched ? 'R2' : 'R1';
    ByteAudioHandler.webFallbackUrl = (it, quality) async {
      return switch (it.id) {
        'vidAAAAAAA1' => Uri.parse('https://aac.saavncdn.com/871/hashone_160.mp4'),
        'vidBBBBBBB2' => Uri.parse(researched
            ? 'https://aac.saavncdn.com/999/hashtwo_160.mp4'
            : 'https://aac.saavncdn.com/423/hashonealt_160.mp4'),
        _ => null,
      };
    };
    await p.playItems([
      s('vidAAAAAAA1', 'Kesariya'),
      s('vidBBBBBBB2', 'Tum Hi Ho'),
    ]);
    await until(() => playingUri('hashone_'), what: 'first sounding');
    await p.skipToNext();
    await until(
      () => p.current.value?.id == 'vidBBBBBBB2' && playingUri('hashtwo'),
      what: 'second song own recording after re-search',
    );
    expect(playingUri('hashone'), isFalse);
  });

  test('three songs in a row: A -> B -> C, same-recording entry skipped',
      () async {
    await p.playItems([
      s('vidAAAAAAA1', 'Kesariya'),
      s('vidBBBBBBB2', 'Kesariya (From "Brahmastra")'),
      s('vidCCCCCCC3', 'Tum Hi Ho'),
      s('vidDDDDDDD4', 'Raataan Lambiyan', artist: 'Jubin Nautiyal'),
    ]);
    final heard = <String>[];
    for (var i = 0; i < 3; i++) {
      await until(() => p.playing && p.current.value != null,
          what: 'song $i playing');
      heard.add(p.current.value!.id);
      final from = p.current.value!.id;
      await p.seek(const Duration(milliseconds: 199500));
      if (i < 2) {
        await until(() => p.current.value?.id != from && p.playing,
            what: 'advance from $from');
      }
    }
    expect(heard, ['vidAAAAAAA1', 'vidCCCCCCC3', 'vidDDDDDDD4']);
  });
}
