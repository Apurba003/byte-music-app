// © 2026 Apurba Laskar
// 2.0.31: Apu Saiyaara Slowed+Reverb iPhone web "Couldn't play".
// Live saboot: catalogue API 402 DEPLOYMENT_DISABLED, byte-proxy
// play 502 bot, alt instances ke aac link 404. Fix: official
// catalogue API (proxy se web, direct native), link probe, dead
// service par dusri service, sab platform.
import 'dart:convert';

import 'package:byte/core/models.dart';
import 'package:byte/core/streams.dart';
import 'package:byte/core/web_stream_fallback.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  const saiyaara = Item(
    kind: ItemKind.song,
    id: 'mnXOHOUyJxU',
    title:
        'Saiyaara - Slowed + Reverb | Mohit Chauhan | Taraannum Mallik | Slowed & Reverb',
    artists: [ArtistRef('Kartik Lofi Mp3')],
    durationSec: 335,
    album: 'Aasman',
  );
  // Live official-API entry (22 Dec): encrypted url decrypts to
  // https://aac.saavncdn.com/868/dd764763d2659f968486b9134fc8a7a2_96.mp4
  const enc =
      'ID2ieOjCrwfgWvL5sXl4B1ImC5QfbsDy2OMy0Al1JJLhletVTnyQUx0HK1gM4xqOYP/ddTUN5Ob4JN2ue353SBw7tS9a8Gtq';

  test('DES decrypt live encrypted_media_url', () {
    expect(WebStreamFallback.decryptSaavnUrl(enc),
        'https://aac.saavncdn.com/868/dd764763d2659f968486b9134fc8a7a2_96.mp4');
    expect(WebStreamFallback.decryptSaavnUrl('garbage!!'), isNull);
  });

  test('slowed title: base + pipe artists nikle', () {
    expect(WebStreamFallback.baseTitle('Saiyaara - Slowed + Reverb'),
        'Saiyaara');
    expect(WebStreamFallback.titlePipeArtists(saiyaara.title),
        ['Mohit Chauhan', 'Taraannum Mallik']);
  });

  test('official shape match: Saiyaara original slowed ke liye baje', () {
    final m = WebStreamFallback.bestMatch(saiyaara, [
      {
        'name': 'Saiyaara',
        'primaryArtists':
            'Sohail Sen, Mohit Chauhan, Tarannum Malik Jain, Kausar Munir',
        'album': {'name': 'Ek Tha Tiger'},
        'duration': '251',
        'downloadUrl': [
          {'quality': '320kbps', 'link': 'https://aac.saavncdn.com/868/x_320.mp4'}
        ],
      },
      {
        'name': 'Saiyaara',
        'primaryArtists': 'Tanishk Bagchi, Faheem Abdullah',
        'album': {'name': 'Saiyaara'},
        'duration': '370',
        'downloadUrl': [
          {'quality': '320kbps', 'link': 'https://aac.saavncdn.com/598/y_320.mp4'}
        ],
      },
    ]);
    expect(m?.links['high'], 'https://aac.saavncdn.com/868/x_320.mp4');
  });

  test('official API via proxy + probe alive -> 320 link', () async {
    final seen = <Uri>[];
    final client = MockClient((req) async {
      seen.add(req.url);
      if (req.url.host == 'aac.saavncdn.com') {
        expect(req.headers['Range'], 'bytes=0-1023');
        return http.Response('x', 206);
      }
      return http.Response(
          jsonEncode({
            'total': 1,
            'results': [
              {
                'id': 'ZyWQEqq7',
                'title': 'Saiyaara',
                'subtitle':
                    'Sohail Sen, Mohit Chauhan, Tarannum Malik Jain, Kausar Munir - Ek Tha Tiger',
                'type': 'song',
                'more_info': {
                  'duration': '251',
                  'album': 'Ek Tha Tiger',
                  'encrypted_media_url': enc,
                },
              }
            ],
          }),
          200);
    });
    final fb = WebStreamFallback(
        client: client,
        proxyEndpoint:
            Uri.parse('https://example.supabase.co/functions/v1/byte-proxy'));
    final url = await fb.urlFor(saiyaara, AudioQuality.high);
    expect(url.toString(),
        'https://aac.saavncdn.com/868/dd764763d2659f968486b9134fc8a7a2_320.mp4');
    // catalogue search proxy se gaya, direct nahi (web CORS)
    expect(seen.first.host, 'example.supabase.co');
    expect(seen.first.queryParameters['u'], contains('jiosaavn.com'));
  });

  test('dead catalogue link (404 probe) -> null, dusri service try ho', () async {
    final client = MockClient((req) async {
      if (req.url.host == 'aac.saavncdn.com') {
        return http.Response('not found', 404);
      }
      return http.Response(
          jsonEncode({
            'results': [
              {
                'title': 'Saiyaara',
                'subtitle': 'Mohit Chauhan - Ek Tha Tiger',
                'type': 'song',
                'more_info': {
                  'duration': '251',
                  'album': 'Ek Tha Tiger',
                  'encrypted_media_url': enc,
                },
              }
            ],
          }),
          200);
    });
    final fb = WebStreamFallback(client: client);
    expect(await fb.urlFor(saiyaara, AudioQuality.high), isNull);
  });
}
