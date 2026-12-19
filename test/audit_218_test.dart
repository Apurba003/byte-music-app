// Byte 2.0.18 playback audit regression tests.
//
// Main bug: the first song repeated instead of the second on
// auto-advance / Next. Root causes covered here:
//  1. A duplicate of the current song next in the queue restarted it
//     on Next (and could be crossfaded into); only the auto-advance
//     path stepped past duplicates.
//  2. On web, a catalogue link belonging to an earlier song could be
//     handed to a later song once any other song had resolved in
//     between (only the last link was remembered), so the first song
//     sounded again under the second song's title.
//  3. A stray JS-bridge 'ended' for the finished song, arriving just
//     after the hand-off, advanced again and skipped the second song.
import 'package:byte/core/models.dart';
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

const aId = 'auditAAAAA1';
const bId = 'auditBBBBB2';
const cId = 'auditCCCCC3';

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
    await p.stop();
  });

  Future<void> until(bool Function() ok, {int ms = 10000, String? what}) async {
    final end = DateTime.now().add(Duration(milliseconds: ms));
    while (!ok()) {
      if (DateTime.now().isAfter(end)) {
        fail(
          'timed out${what == null ? '' : ' waiting for $what'}; '
          'current=${p.current.value?.id} playing=${p.playing} '
          'loading=${p.loading.value}',
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
  }

  bool playingUri(String part) => fakeAudio.players.values.any(
    (x) => x.playing && (x.uri?.contains(part) ?? false),
  );
  bool playingId(String id) => playingUri('/$id/');

  test('Next steps past a duplicate of the first song to the second', () async {
    await p.playItems([s(aId), s(aId), s(bId)]);
    await until(() => playingId(aId), what: 'first song playing');
    await p.skipToNext();
    await until(
      () => p.current.value?.id == bId && playingId(bId),
      what: 'second distinct song after Next',
    );
    expect(p.queueModel.position, 2);
    expect(playingId(aId), isFalse);
  });

  test(
    'crossfade does not blend into a duplicate of the current song',
    () async {
      sv.settings.crossfadeSeconds = 2;
      fakeAudio.durationFor = (_) => const Duration(seconds: 60);
      await p.playItems([s(aId, sec: 60), s(aId, sec: 60), s(bId, sec: 60)]);
      await until(() => playingId(aId), what: 'first song playing');
      await p.seek(const Duration(milliseconds: 59500));
      await until(
        () => p.current.value?.id == bId && playingId(bId),
        what: 'distinct second song after song end',
      );
      expect(p.queueModel.position, 2);
      expect(playingId(aId), isFalse);
    },
  );

  test('web: a link belonging to an earlier song is never handed to a later '
      'song, even after another song resolved in between', () async {
    p.webLockMode = true;
    p.pageHidden = () => false;
    final invalidated = <String>[];
    var bResearched = false;
    ByteAudioHandler.webPlayUrl = (id, quality) =>
        Uri.parse('https://proxy.example/$id');
    ByteAudioHandler.webInvalidate = (id) async {
      invalidated.add(id);
      if (id == bId) bResearched = true;
    };
    ByteAudioHandler.webFallbackUrl = (it, quality) async {
      return switch (it.id) {
        aId => Uri.parse('https://cdn.example/$aId.mp4?sig=one'),
        cId => Uri.parse('https://cdn.example/$cId.mp4'),
        // Catalogue wrong match: B first resolves to A's audio file,
        // re-signed (different query, same path). Exact-string link
        // ownership missed this and A replayed under B's title.
        // Only after invalidation does the fresh search find B's own.
        bId => Uri.parse(
          bResearched
              ? 'https://cdn.example/$bId.mp4'
              : 'https://cdn.example/$aId.mp4?sig=two',
        ),
        _ => null,
      };
    };

    await p.playItems([s(aId), s(cId), s(bId)]);
    await until(() => playingUri('$aId.mp4'), what: 'song A sounding');
    await p.skipToNext();
    await until(
      () => p.current.value?.id == cId && playingUri('$cId.mp4'),
      what: 'song C sounding (intervening resolve)',
    );
    await p.skipToNext();
    await until(
      () => p.current.value?.id == bId && playingUri('$bId.mp4'),
      what: 'song B sounding from its own link',
    );
    expect(invalidated, contains(bId));
    expect(
      playingUri('$aId.mp4'),
      isFalse,
      reason: 'first song must not repeat under the second title',
    );
  });

  test('stray bridge ended right after the hand-off does not skip the '
      'second song', () async {
    fakeAudio.durationFor = (_) => const Duration(seconds: 60);
    await p.playItems([s(aId, sec: 60), s(bId, sec: 60), s(cId, sec: 60)]);
    await until(() => playingId(aId), what: 'first song playing');
    await p.seek(const Duration(milliseconds: 59500));
    await until(
      () => p.current.value?.id == bId && playingId(bId),
      what: 'auto-advance to second song',
    );
    // The finished song's element reports 'ended' late via the JS
    // bridge: it must not advance B -> C.
    p.handleMediaAction('ended');
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(p.current.value?.id, bId);
    expect(playingId(bId), isTrue);
  });
}
