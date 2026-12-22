// © 2026 Apurba Laskar
// 2.0.30 supervisor: A hang, user B tap, A ka timer B ka deck na mare.
import 'dart:async';
import 'dart:convert';

import 'package:byte/core/innertube.dart';
import 'package:byte/core/models.dart';
import 'package:byte/core/net.dart';
import 'package:byte/core/streams.dart';
import 'package:byte/player/byte_handler.dart';
import 'package:byte/player/queue.dart' as q;
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';

import 'helpers.dart';

class HangAudio extends FakeJustAudio {
  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async {
    final p = HangPlayer(request.id, this);
    players[request.id] = p;
    allPlayers.add(p);
    return p;
  }
}

class HangPlayer extends FakePlayerPlatform {
  HangPlayer(super.id, super.owner);
  bool disposed = false;
  @override
  Future<LoadResponse> load(LoadRequest request) async {
    var m = request.audioSourceMessage;
    if (m is ConcatenatingAudioSourceMessage && m.children.isNotEmpty) {
      m = m.children.first;
    }
    final uri = m is UriAudioSourceMessage ? m.uri : '';
    if (uri.contains('hang')) {
      loads.add('hang');
      await Completer<void>().future;
    }
    return super.load(request);
  }

  @override
  Future<DisposeResponse> dispose(DisposeRequest request) async {
    disposed = true;
    return super.dispose(request);
  }
}

Item song(String id) => Item(
      kind: ItemKind.song,
      id: id,
      title: id,
      artists: const [ArtistRef('A')],
      durationSec: 200,
    );

void main() {
  test('race: A hang, B tap, A timer fire — B baje, deck dispose na ho',
      () async {
    final sv = await makeServices();
    final hang = HangAudio();
    JustAudioPlatform.instance = hang;
    fakeAudio = hang;
    final p = ByteAudioHandler(
        resolver: sv.resolver, yt: sv.yt, library: sv.library, settings: sv.settings);
    p.webLockMode = true;
    p.pageHidden = () => false;
    p.queueModel.setShuffle(false);
    p.queueModel.repeat = q.RepeatMode.off;
    sv.settings.autoplay = false;
    sv.settings.normalizeVolume = false;
    p.loadTimeout = const Duration(milliseconds: 600);
    p.retryBackoff = (_) => Duration.zero;
    p.webSilenceAll = () {};
    var retired = 0;
    p.webRetireElement = () => retired++;
    p.webAudioState = () {
      if (hang.players.isEmpty) return null;
      final d = hang.players.values.last;
      return (posMs: 0, paused: !d.playing, readyState: 4, src: d.uri ?? '');
    };
    hang.failLoad = (uri) => uri.contains('proxy.example'); // B recovery alternation ke baad catalogue
    ByteAudioHandler.webPlayUrl = (id, quality) => Uri.parse('https://proxy.example/$id');
    ByteAudioHandler.webFallbackUrl = (it, quality) async => Uri.parse(
        it.id == 'a' ? 'https://cdn.example/hang.mp4' : 'https://cdn.example/good.mp4');
    addTearDown(() async {
      ByteAudioHandler.webFallbackUrl = null;
      ByteAudioHandler.webPlayUrl = null;
      await p.stop();
    });
    unawaited(p.playItems([song('a'), song('b')]));
    // A load hang mein gaya, phir user B tap karta hai (A timer se pehle).
    await Future<void>.delayed(const Duration(milliseconds: 250));
    unawaited(p.skipToNext());
    // A ka timer (~600ms) fire ho chuka, B ka (~850ms) abhi nahi:
    // is beech deck retire/dispose hua toh A timer ne B ko mara.
    await Future<void>.delayed(const Duration(milliseconds: 450));
    expect(retired, 0, reason: 'A timer ne B ka deck retire kar diya');
    expect(hang.players.values.any((x) => (x as HangPlayer).disposed), isFalse,
        reason: 'A timer ne B ka deck dispose kar diya');
    final end = DateTime.now().add(const Duration(seconds: 8));
    while (!hang.players.values
        .any((x) => x.playing && (x.uri?.contains('good') ?? false))) {
      if (DateTime.now().isAfter(end)) {
        fail('B nahi baja: ${hang.players.values.map((x) => '${x.uri} playing=${x.playing} disposed=${(x as HangPlayer).disposed}').toList()} retired=$retired');
      }
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    expect(p.current.value?.id, 'b');
    debugPrint('race ok players=${hang.players.length} retired=$retired');
  });

  test('resolve overall deadline: sab client hang, cap par error', () async {
    final net = FakeNet((r, body) async {
      final u = r.url.toString();
      if (u.contains('sw.js_data')) {
        return NetResponse(200, const {},
            Uint8List.fromList(utf8.encode(r')]}' + '\n[["CgtFakeVisitorData"]]')));
      }
      await Completer<void>().future;
      return null;
    });
    final resolver = StreamResolver(InnerTube(net))
      ..clientTimeout = const Duration(seconds: 5)
      ..resolveDeadline = const Duration(milliseconds: 700);
    final sw = Stopwatch()..start();
    await expectLater(
      resolver.resolve('song', AudioQuality.high, preferMp4: true),
      throwsA(isA<TimeoutException>()),
    );
    expect(sw.elapsed, lessThan(const Duration(seconds: 3)));
  });
}
