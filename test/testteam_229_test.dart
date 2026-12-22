// © 2026 Apurba Laskar
// TEST TEAM (independent) — 2.0.29 acceptance: iPhone web gaana load nahi,
// MP4A 50kbps itag139 par 0:00 atka (Apu video 22 Dec).
// Rule: iOS par highest MP4 pehle, 50kbps sabse last; source hang/fail
// ho toh dusra source try ho, 0:00 par atka na rahe; load timeout lage.
import 'dart:async';

import 'package:byte/core/innertube.dart';
import 'package:byte/core/models.dart';
import 'package:byte/core/streams.dart';
import 'package:byte/player/byte_handler.dart';
import 'package:byte/player/queue.dart' as q;
import 'package:byte/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';

import 'helpers.dart';

Map<String, dynamic> fmt(int itag, String mime, int kbps) => {
      'itag': itag,
      'mimeType': mime,
      'bitrate': kbps * 1000,
      'contentLength': '900000',
      'approxDurationMs': '200000',
      'url': 'https://media.example/x/$itag?expire=4102444800',
    };

Map<String, dynamic> playerOf(List<Map<String, dynamic>> fmts) => {
      '_client': 'IOS',
      'streamingData': {'adaptiveFormats': fmts}
    };

const mp4 = 'audio/mp4; codecs="mp4a.40.2"';
const opus = 'audio/webm; codecs="opus"';

/// Load kabhi complete na ho (iPhone par atka hua element).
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
    // audioSourceMessage.toString() mein uri nahi hota (Concatenating
    // wrapper hai): uri andar se nikaalo, warna load hang hota hi nahi
    // aur test galat wajah se fail hota hai (build team note, 2.0.29).
    var m = request.audioSourceMessage;
    if (m is ConcatenatingAudioSourceMessage && m.children.isNotEmpty) {
      m = m.children.first;
    }
    final uri = m is UriAudioSourceMessage ? m.uri : '';
    if (uri.contains('hang')) {
      loads.add('hang');
      await Completer<void>().future; // kabhi nahi
    }
    return super.load(request);
  }
}

void main() {
  group('iOS format chunav', () {
    test('highest MP4 pehle: 141/256 jeete, 139/50 nahi, opus ignore', () {
      final s = pickAudioStream(
        playerOf([fmt(139, mp4, 50), fmt(251, opus, 160), fmt(140, mp4, 130), fmt(141, mp4, 256)]),
        AudioQuality.high,
        preferMp4: true,
      )!;
      expect(s.itag, 141);
    });

    test('sirf 139+140 hon toh 140, 50kbps last resort', () {
      final s = pickAudioStream(
        playerOf([fmt(139, mp4, 50), fmt(140, mp4, 130)]),
        AudioQuality.high,
        preferMp4: true,
      )!;
      expect(s.itag, 140);
    });

    test('resolver: pehla client sirf 139 de toh dusre client ka 140 aaye', () async {
      var calls = 0;
      final net = FakeNet((r, body) {
        if (r.url.toString().contains('/player')) {
          calls++;
          // pehla client: sirf itag139; baki: 140 bhi hai
          return jsonRes({
            'playabilityStatus': {'status': 'OK'},
            'streamingData': {
              'adaptiveFormats': calls == 1
                  ? [fmt(139, mp4, 50)]
                  : [fmt(139, mp4, 50), fmt(140, mp4, 130)],
            }
          });
        }
        return null;
      });
      final resolver = StreamResolver(InnerTube(net));
      final s = await resolver.resolve('vid1', AudioQuality.high, preferMp4: true, probe: false);
      expect(s.itag, 140, reason: '50kbps par rukna nahi chahiye jab dusra client 130 de raha hai');
    });
  });

  group('web load hang/fail -> dusra source', () {
    late Services sv;
    late ByteAudioHandler p;
    final askedQuality = <AudioQuality>[];
    var fallbackCalls = 0;

    Item song() => const Item(
        kind: ItemKind.song, id: 's1', title: 'Song', artists: [ArtistRef('A')], durationSec: 200);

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
      p.loadTimeout = const Duration(milliseconds: 400);
      p.retryBackoff = (_) => Duration.zero;
      askedQuality.clear();
      fallbackCalls = 0;
      ByteAudioHandler.webPlayUrl = (id, quality) => Uri.parse('https://proxy.example/$id');
      p.webSilenceAll = () {};
      p.webAudioState = () {
        if (fakeAudio.players.isEmpty) return null;
        final d = fakeAudio.players.values.first;
        return (posMs: 0, paused: !d.playing, readyState: 4, src: d.uri ?? '');
      };
    });
    tearDown(() async {
      ByteAudioHandler.webFallbackUrl = null;
      ByteAudioHandler.webPlayUrl = null;
      await p.stop();
    });

    Future<void> until(bool Function() ok, String what) async {
      final end = DateTime.now().add(const Duration(seconds: 8));
      while (!ok()) {
        if (DateTime.now().isAfter(end)) fail('timeout: $what');
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
    }

    bool sounding(String part) =>
        fakeAudio.players.values.any((x) => x.playing && (x.uri?.contains(part) ?? false));

    test('pehla source load fail -> dusra source baje, quality high hi rahe (139 par na gire)', () async {
      fakeAudio.failLoad = (uri) => uri.contains('dead') || uri.contains('proxy.example'); // 2.0.31: dead catalogue -> proxy -> catalogue fresh
      ByteAudioHandler.webFallbackUrl = (it, quality) async {
        askedQuality.add(quality);
        fallbackCalls++;
        return Uri.parse(fallbackCalls == 1 ? 'https://cdn.example/dead.mp4' : 'https://cdn.example/good.mp4');
      };
      await p.playItems([song()]);
      await until(() => sounding('good'), 'dusra source bajna chahiye');
      // 2.0.32: iPhone web 160 se shuru (stutter), 139/low par kabhi nahi.
      expect(askedQuality.every((x) => x != AudioQuality.low), isTrue,
          reason: 'retry mein quality step-down karke 50kbps wale par nahi girna chahiye: $askedQuality');
    });

    test('pehla source load hang (0:00 atka) -> timeout ke baad dusra source baje', () async {
      // hang wala fake lagao (naya handler, decks isi fake par banein)
      final hang = HangAudio();
      JustAudioPlatform.instance = hang;
      fakeAudio = hang;
      p = ByteAudioHandler(
          resolver: sv.resolver, yt: sv.yt, library: sv.library, settings: sv.settings);
      p.webLockMode = true;
      p.pageHidden = () => false;
      p.queueModel.setShuffle(false);
      p.queueModel.repeat = q.RepeatMode.off;
      p.loadTimeout = const Duration(milliseconds: 400);
      p.retryBackoff = (_) => Duration.zero;
      p.webSilenceAll = () {};
      p.webAudioState = () {
        if (hang.players.isEmpty) return null;
        final d = hang.players.values.first;
        return (posMs: 0, paused: !d.playing, readyState: 4, src: d.uri ?? '');
      };
      hang.failLoad = (uri) => uri.contains('proxy.example'); // alternation: hang catalogue -> proxy fail -> catalogue fresh
      ByteAudioHandler.webFallbackUrl = (it, quality) async {
        askedQuality.add(quality);
        fallbackCalls++;
        return Uri.parse(fallbackCalls == 1 ? 'https://cdn.example/hang.mp4' : 'https://cdn.example/good.mp4');
      };
      final sw = Stopwatch()..start();
      await p.playItems([song()]);
      await until(
          () => hang.players.values.any((x) => x.playing && (x.uri?.contains('good') ?? false)),
          'hang ke baad dusra source');
      expect(sw.elapsed, lessThan(const Duration(seconds: 6)),
          reason: 'load timeout jaldi lage, gaana 0:00 par atka na rahe');
    });
  });
}
