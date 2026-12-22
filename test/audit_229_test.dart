// © 2026 Apurba Laskar
// 2.0.29: iPhone par gaana load hi nahi ho raha tha — MP4A 50 kbps
// itag 139 mila (sabse low) aur woh bhi 0:00 par atka raha.
import 'dart:async';
import 'dart:convert';

import 'package:byte/core/innertube.dart';
import 'package:byte/core/net.dart';
import 'package:byte/core/models.dart';
import 'package:byte/core/streams.dart';
import 'package:byte/player/byte_handler.dart';
import 'package:byte/player/queue.dart' as q;
import 'package:flutter/foundation.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers.dart';

Map<String, dynamic> fmt(int itag, int kbps, int len) => {
      'itag': itag,
      'mimeType': itag == 251
          ? 'audio/webm; codecs="opus"'
          : 'audio/mp4; codecs="mp4a.40.2"',
      'bitrate': kbps * 1000,
      'contentLength': '$len',
      'approxDurationMs': '200000',
      'url': 'https://media.example/song/$itag?expire=4102444800',
    };

Map<String, dynamic> playerOf(List<Map<String, dynamic>> fmts) => {
      'playabilityStatus': {'status': 'OK'},
      'streamingData': {'adaptiveFormats': fmts},
    };

/// Platform load sach mein hang: uri message ke andar se nikaal ke
/// pehchano (audioSourceMessage.toString() mein uri hota hi nahi).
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
}

String clientOf(String body) =>
    ((jsonDecode(body) as Map)['context']['client']['clientName']) as String;

void main() {
  test('preferMp4: sirf Opus mile toh null (iOS par bajega hi nahi)', () {
    final p = playerOf([fmt(251, 160, 3000000)])..['_client'] = 'IOS';
    expect(pickAudioStream(p, AudioQuality.high, preferMp4: true), isNull);
  });

  test('pehla client sirf itag139, dusre par itag140 (probe jawab na de tab bhi 140 jeete)',
      () async {
    final net = FakeNet((r, body) async {
      final u = r.url.toString();
      if (u.contains('sw.js_data')) {
        return NetResponse(200, const {},
            Uint8List.fromList(utf8.encode(')]}\'\n[[\"CgtFakeVisitorData\"]]')));
      }
      if (u.contains('/player')) {
        // VISIONOS (pehla) sirf sabse low 139 deta hai; baki 140.
        return jsonRes(clientOf(body) == 'VISIONOS'
            ? playerOf([fmt(139, 50, 1200000)])
            : playerOf([fmt(139, 50, 1200000), fmt(140, 128, 3000000)]));
      }
      if (u.contains('media.example')) {
        // Range probe ka jawab saaf nahi (web proxy jaisa): 416.
        return NetResponse(416, const {}, Uint8List(0));
      }
      return null;
    });
    final resolver = StreamResolver(InnerTube(net));
    final s = await resolver.resolve('song', AudioQuality.high,
        preferMp4: true);
    expect(s.itag, 140, reason: '50kbps wala last resort hai, pehle nahi');
    expect(s.bitrate, greaterThanOrEqualTo(128000));
  });

  test('pehla source hang: timeout par dusra client, gaana atke nahi',
      () async {
    final net = FakeNet((r, body) async {
      final u = r.url.toString();
      if (u.contains('sw.js_data')) {
        return NetResponse(200, const {},
            Uint8List.fromList(utf8.encode(')]}\'\n[[\"CgtFakeVisitorData\"]]')));
      }
      if (u.contains('/player')) {
        if (clientOf(body) == 'VISIONOS') {
          await Completer<void>().future; // kabhi jawab nahi
        }
        return jsonRes(playerOf([fmt(140, 128, 3000000)]));
      }
      if (u.contains('media.example')) {
        return NetResponse(206, const {}, Uint8List(2048));
      }
      return null;
    });
    final resolver = StreamResolver(InnerTube(net))
      ..clientTimeout = const Duration(milliseconds: 300);
    final s = await resolver
        .resolve('song', AudioQuality.high, preferMp4: true)
        .timeout(const Duration(seconds: 10));
    expect(s.itag, 140);
  });

  test('quality khoj: ek client hang, dusra 140 de — mila hua discard na ho',
      () async {
    final net = FakeNet((r, body) async {
      final u = r.url.toString();
      if (u.contains('sw.js_data')) {
        return NetResponse(200, const {},
            Uint8List.fromList(utf8.encode(')]}\'\n[[\"CgtFakeVisitorData\"]]')));
      }
      if (u.contains('/player')) {
        final c = clientOf(body);
        if (c == 'VISIONOS') {
          return jsonRes(playerOf([fmt(139, 50, 1200000)]));
        }
        if (c == 'ANDROID_VR') await Completer<void>().future;
        return jsonRes(playerOf([fmt(140, 128, 3000000)]));
      }
      if (u.contains('media.example')) {
        return NetResponse(206, const {}, Uint8List(2048));
      }
      return null;
    });
    final resolver = StreamResolver(InnerTube(net))
      ..sweepTimeout = const Duration(milliseconds: 800);
    final sw = Stopwatch()..start();
    final s = await resolver.resolve('song', AudioQuality.high,
        preferMp4: true);
    expect(s.itag, 140);
    expect(sw.elapsed, lessThan(const Duration(seconds: 5)),
        reason: 'khoj play ko zyada rok na de');
  });

  test('web load hang: timeout par deck badle, dusra source baje', () async {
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
    p.loadTimeout = const Duration(milliseconds: 400);
    p.retryBackoff = (_) => Duration.zero;
    p.webSilenceAll = () {};
    p.webAudioState = () {
      if (hang.players.isEmpty) return null;
      final d = hang.players.values.first;
      return (posMs: 0, paused: !d.playing, readyState: 4, src: d.uri ?? '');
    };
    var calls = 0;
    hang.failLoad = (uri) => uri.contains('proxy.example'); // 2.0.31 alternation ke baad catalogue fresh
    ByteAudioHandler.webPlayUrl = (id, quality) => Uri.parse('https://proxy.example/$id');
    ByteAudioHandler.webFallbackUrl = (it, quality) async {
      calls++;
      return Uri.parse(
          calls == 1 ? 'https://cdn.example/hang.mp4' : 'https://cdn.example/good.mp4');
    };
    addTearDown(() async {
      ByteAudioHandler.webFallbackUrl = null;
      ByteAudioHandler.webPlayUrl = null;
      await p.stop();
    });
    final sw = Stopwatch()..start();
    await p.playItems([
      const Item(
          kind: ItemKind.song,
          id: 's1',
          title: 'Song',
          artists: [ArtistRef('A')],
          durationSec: 200)
    ]);
    final end = DateTime.now().add(const Duration(seconds: 8));
    while (!hang.players.values
        .any((x) => x.playing && (x.uri?.contains('good') ?? false))) {
      if (DateTime.now().isAfter(end)) {
        fail('hang ke baad dusra source nahi baja: '
            '${hang.players.values.map((x) => '${x.uri} playing=${x.playing}').toList()}');
      }
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    expect(sw.elapsed, lessThan(const Duration(seconds: 6)));
    debugPrint('hang recovery ${sw.elapsedMilliseconds}ms calls=$calls');
  });
}
