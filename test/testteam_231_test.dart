// © 2026 Apurba Laskar
// TEST TEAM (independent) — 2.0.30 ke baad iPhone: "Couldn't play
// Saiyaara Slowed+Reverb" (Apu video 22 Dec shaam).
// Live saboot (22 Dec): pehli service (JioSaavn catalogue API
// jiosaavn-api-privatecvc2.vercel.app) 402 DEPLOYMENT_DISABLED de rahi
// hai, CORS bhi nahi; dusri service (byte-proxy play) ping 200,
// range 206 audio/mp4, CORS theek. Rule: pehli service fail ho toh
// dusri baje; "Couldn't play" tabhi aaye jab SAB service fail hon.
import 'package:byte/core/models.dart';
import 'package:byte/core/streams.dart';
import 'package:byte/player/byte_handler.dart';
import 'package:byte/player/queue.dart' as q;
import 'package:byte/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers.dart';

void main() {
  late Services sv;
  late ByteAudioHandler p;
  var fallbackCalls = 0;
  var proxyCalls = 0;

  Item song(String id, String title) => Item(
      kind: ItemKind.song,
      id: id,
      title: title,
      artists: const [ArtistRef('Tanishk Bagchi')],
      durationSec: 360);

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
    p.loadTimeout = const Duration(milliseconds: 600);
    p.retryBackoff = (_) => Duration.zero;
    p.maxAttempts = 3;
    fallbackCalls = 0;
    proxyCalls = 0;
    ByteAudioHandler.webPlayUrl = (id, quality) {
      proxyCalls++;
      return Uri.parse('https://proxy.example/play/$id');
    };
    ByteAudioHandler.webInvalidate = (_) async {};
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
    ByteAudioHandler.webInvalidate = null;
    await p.stop();
  });

  Future<void> until(bool Function() ok, String what) async {
    final end = DateTime.now().add(const Duration(seconds: 10));
    while (!ok()) {
      if (DateTime.now().isAfter(end)) fail('timeout: $what');
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
  }

  bool sounding(String part) =>
      fakeAudio.players.values.any((x) => x.playing && (x.uri?.contains(part) ?? false));

  test('pehli service band (402/null) -> dusri service (proxy) baje, error na aaye', () async {
    ByteAudioHandler.webFallbackUrl = (it, quality) async {
      fallbackCalls++;
      return null; // catalogue API 402 DEPLOYMENT_DISABLED
    };
    await p.playItems([song('saiyaara1', 'Saiyaara Slowed+Reverb')]);
    await until(() => sounding('proxy.example'), 'proxy se bajna chahiye');
    expect(p.notice.value, isNull, reason: 'dusri service baj gayi toh Couldn\'t play nahi');
    expect(p.error.value, isNull);
  });

  test('pehli service dead link de -> dusri service (proxy) baje, wahi dead link baar baar nahi', () async {
    fakeAudio.failLoad = (uri) => uri.contains('dead');
    ByteAudioHandler.webFallbackUrl = (it, quality) async {
      fallbackCalls++;
      return Uri.parse('https://cdn.example/dead.mp4');
    };
    await p.playItems([song('saiyaara2', 'Saiyaara Slowed+Reverb')]);
    await until(() => sounding('proxy.example'),
        'dead catalogue link ke baad proxy bajna chahiye (fallbackCalls=$fallbackCalls proxyCalls=$proxyCalls)');
    expect(p.notice.value, isNull);
  });

  test('proxy fail -> pehli service ka good link baje (order ulta ho tab bhi)', () async {
    fakeAudio.failLoad = (uri) => uri.contains('proxy.example');
    ByteAudioHandler.webFallbackUrl = (it, quality) async {
      fallbackCalls++;
      // pehli baar null (proxy try hoga, fail), retry par good link
      return fallbackCalls == 1 ? null : Uri.parse('https://cdn.example/good.mp4');
    };
    await p.playItems([song('saiyaara3', 'Saiyaara Slowed+Reverb')]);
    await until(() => sounding('good'), 'proxy fail ke baad catalogue link bajna chahiye');
    expect(p.notice.value, isNull);
  });

  test('sab service fail -> tabhi Couldn\'t play aaye, ek hi baar skip ho', () async {
    fakeAudio.failLoad = (_) => true;
    ByteAudioHandler.webFallbackUrl = (it, quality) async {
      fallbackCalls++;
      return Uri.parse('https://cdn.example/dead.mp4');
    };
    await p.playItems([
      song('saiyaara4', 'Saiyaara Slowed+Reverb'),
      song('next1', 'Next Song'),
    ]);
    // dono service try hui hon, phir notice + skip
    await until(() => p.notice.value != null, 'sab fail par notice aana chahiye');
    expect(proxyCalls, greaterThan(0),
        reason: 'error se pehle dusri service (proxy) try honi chahiye thi');
    expect(fallbackCalls, greaterThan(0));
    expect(p.notice.value, contains('Saiyaara'));
  });
}
