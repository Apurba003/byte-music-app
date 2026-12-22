import 'package:byte/core/models.dart';
import 'package:byte/core/streams.dart';
import 'package:byte/core/web_stream_fallback.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  const item = Item(
    kind: ItemKind.song,
    id: 'abc',
    title: 'Gehra Hua',
    artists: [ArtistRef('Arijit Singh', '1')],
    durationSec: 362,
  );
  final results = <Map>[
    {
      'name': 'Some Other Song',
      'primaryArtists': 'Someone Else',
      'duration': '200',
      'downloadUrl': [
        {'quality': '320kbps', 'link': 'https://aac.saavncdn.com/x_320.mp4'}
      ],
    },
    {
      'name': 'Gehra Hua (From &quot;Dhurandhar&quot;)',
      'primaryArtists': 'Arijit Singh, Shashwat Sachdev',
      'duration': '362',
      'downloadUrl': [
        {'quality': '96kbps', 'link': 'https://aac.saavncdn.com/y_96.mp4'},
        {'quality': '160kbps', 'link': 'https://aac.saavncdn.com/y_160.mp4'},
        {'quality': '320kbps', 'link': 'https://aac.saavncdn.com/y_320.mp4'},
      ],
    },
  ];

  test('picks the matching song at the asked quality', () {
    expect(WebStreamFallback.pickMatch(item, results, AudioQuality.high).toString(), 'https://aac.saavncdn.com/y_320.mp4');
    expect(WebStreamFallback.pickMatch(item, results, AudioQuality.low).toString(), 'https://aac.saavncdn.com/y_96.mp4');
  });

  test('no confident match returns null', () {
    expect(WebStreamFallback.pickMatch(item, [results.first], AudioQuality.high), isNull);
  });

  // 2.0.3: query variants race in parallel; first confident match wins
  // and repeat taps share/cache instead of searching again.
  test('parallel race + cache: one search round, then instant', () async {
    var calls = 0;
    final client = MockClient((req) async {
      calls++;
      await Future<void>.delayed(const Duration(milliseconds: 300));
      return http.Response(
        '{"data":{"results":[{"name":"Gehra Hua","primaryArtists":"Arijit Singh","duration":"362","downloadUrl":[{"quality":"320kbps","link":"https://aac.saavncdn.com/y_320.mp4"}]}]}}',
        200,
      );
    });
    final fb = WebStreamFallback(client: client);
    final sw = Stopwatch()..start();
    final url = await fb.urlFor(item, AudioQuality.high);
    sw.stop();
    expect(url.toString(), 'https://aac.saavncdn.com/y_320.mp4');
    // Sequential would take 3 x 300ms if early queries missed; race
    // ~300ms + 300ms link probe (2.0.31: bajta source verify).
    expect(sw.elapsedMilliseconds, lessThan(1000));
    final callsAfterFirst = calls;
    final again = await fb.urlFor(item, AudioQuality.high);
    expect(again, url);
    expect(calls, callsAfterFirst); // cached, no new search
  });

  // 2.0.4 QA: a prefetch at one quality and a tap at another share ONE
  // search round for the song (not two), and each gets its own quality.
  test('concurrent qualities share one search round', () async {
    var calls = 0;
    final client = MockClient((req) async {
      calls++;
      await Future<void>.delayed(const Duration(milliseconds: 200));
      return http.Response(
        '{"data":{"results":[{"name":"Gehra Hua","primaryArtists":"Arijit Singh","duration":"362","downloadUrl":[{"quality":"96kbps","link":"https://aac.saavncdn.com/y_96.mp4"},{"quality":"320kbps","link":"https://aac.saavncdn.com/y_320.mp4"}]}]}}',
        200,
      );
    });
    final fb = WebStreamFallback(client: client);
    final both = await Future.wait([fb.urlFor(item, AudioQuality.low), fb.urlFor(item, AudioQuality.high)]);
    expect(both[0].toString(), 'https://aac.saavncdn.com/y_96.mp4');
    expect(both[1].toString(), 'https://aac.saavncdn.com/y_320.mp4');
    // one round = query variants of a single resolve (≤3) + 1 link
    // probe (2.0.31), not two search rounds
    expect(calls, lessThanOrEqualTo(4));
  });

  // 2.0.4 QA: missing asked quality falls to the nearest at-or-above,
  // never silently to the lowest link in the map.
  test('quality fallback picks nearest at-or-above, else best', () {
    final links = {'low': 'l', 'high': 'h'};
    expect(WebStreamFallback.pickLink(links, AudioQuality.normal), 'h');
    expect(WebStreamFallback.pickLink(links, AudioQuality.high), 'h');
    expect(WebStreamFallback.pickLink({'low': 'l', 'normal': 'n'}, AudioQuality.high), 'n');
    expect(WebStreamFallback.pickLink(const {}, AudioQuality.high), isNull);
  });

  // 2.0.11: live catalogue failures (90 songs tested 18 Dec).
  group('messy titles and wrong versions', () {
    Item song(String title, String artist, int sec, {String? album}) => Item(
          kind: ItemKind.song,
          id: 'x$title',
          title: title,
          artists: [ArtistRef(artist, '1')],
          durationSec: sec,
          album: album,
        );
    Map cand(String name, String artists, int dur, String link) => {
          'name': name,
          'primaryArtists': artists,
          'duration': '$dur',
          'downloadUrl': [
            {'quality': '320kbps', 'link': link}
          ],
        };

    test('cleanTitle strips YouTube mess', () {
      expect(WebStreamFallback.cleanTitle('Bekhayali (Full Song) Kabir Singh | Shahid Kapoor | Sachet Tandon'), 'Bekhayali Kabir Singh');
      expect(WebStreamFallback.cleanTitle('Tum Hi Ho (From "Aashiqui 2")'), 'Tum Hi Ho');
      expect(WebStreamFallback.cleanTitle('Kesariya [Official Video]'), 'Kesariya');
    });

    test('channel names are not artists', () {
      final it = Item(kind: ItemKind.song, id: 'c', title: 'Shayad', artists: const [ArtistRef('T-Series', '1'), ArtistRef('Arijit Singh', '2')]);
      expect(WebStreamFallback.cleanArtists(it), ['Arijit Singh']);
      final topic = Item(kind: ItemKind.song, id: 'c2', title: 'X', artists: const [ArtistRef('Arijit Singh - Topic', '1')]);
      expect(WebStreamFallback.cleanArtists(topic), ['Arijit Singh']);
    });

    test('Senorita picks Shawn Mendes over the Hindi Senorita', () {
      final it = song('Senorita', 'Shawn Mendes', 191);
      final m = WebStreamFallback.bestMatch(it, [
        cand('Senorita', 'Farhan Akhtar, Hrithik Roshan', 229, 'https://x/hindi.mp4'),
        cand('Señorita', 'Shawn Mendes, Camila Cabello', 191, 'https://x/real.mp4'),
      ]);
      expect(m?.links['high'], 'https://x/real.mp4');
    });

    test('Pasoori karaoke-only catalogue does not play karaoke under the real title', () {
      final it = song('Pasoori', 'Ali Sethi', 264);
      final m = WebStreamFallback.bestMatch(it, [
        cand('Pasoori (Originally Performed by Shae Gill & Ali Sethi)', 'Backing Business', 218, 'https://x/cover.mp4'),
        cand('Pasoori', 'Zed70', 153, 'https://x/zed.mp4'),
      ]);
      // Karaoke backing track is not the song: no match, caller falls
      // through to the server address instead of wrong audio + lyrics.
      expect(m, isNull);
    });

    test('remix/cover penalised when the original is present', () {
      final it = song('Mere Rashke Qamar', 'Nusrat Fateh Ali Khan', 293);
      final m = WebStreamFallback.bestMatch(it, [
        cand('Mere Rashke Qamar (Rock Version)[Remix By Digvijay]', 'Tanishk Bagchi', 238, 'https://x/remix.mp4'),
        cand('Mere Rashke Qamar', 'Altaf Raja', 293, 'https://x/orig.mp4'),
      ]);
      expect(m?.links['high'], 'https://x/orig.mp4');
    });

    test('messy YouTube title matches clean catalogue name', () {
      final it = song('Bekhayali (Full Song) Kabir Singh | Shahid Kapoor', 'Sachet Tandon', 371);
      final m = WebStreamFallback.bestMatch(it, [
        cand('Bekhayali', 'Sachet Tandon, Sachet-Parampara', 371, 'https://x/b.mp4'),
      ]);
      expect(m?.links['high'], 'https://x/b.mp4');
    });

    test('second round searches broader when round one misses', () async {
      final queries = <String>[];
      final client = MockClient((req) async {
        final q = req.url.queryParameters['query'] ?? '';
        queries.add(q);
        if (q == 'Shayad') {
          return http.Response(
            '{"data":{"results":[{"name":"Shayad","primaryArtists":"Pritam, Arijit Singh","duration":"247","downloadUrl":[{"quality":"320kbps","link":"https://x/shayad.mp4"}]}]}}',
            200,
          );
        }
        return http.Response('{"data":{"results":[]}}', 200);
      });
      final fb = WebStreamFallback(client: client);
      final it = Item(kind: ItemKind.song, id: 'shayad1', title: 'Shayad (From "Love Aaj Kal")', artists: const [ArtistRef('Arijit Singh', '1')], durationSec: 247, album: 'Love Aaj Kal');
      final url = await fb.urlFor(it, AudioQuality.high);
      expect(url.toString(), 'https://x/shayad.mp4');
      expect(queries, contains('Shayad'));
    });

    test('invalidate drops the cached dead link and re-searches', () async {
      var calls = 0;
      final client = MockClient((req) async {
        calls++;
        return http.Response(
          '{"data":{"results":[{"name":"Gehra Hua","primaryArtists":"Arijit Singh","duration":"362","downloadUrl":[{"quality":"320kbps","link":"https://x/v$calls.mp4"}]}]}}',
          200,
        );
      });
      final fb = WebStreamFallback(client: client);
      final first = await fb.urlFor(item, AudioQuality.high);
      await fb.invalidate(item.id);
      final second = await fb.urlFor(item, AudioQuality.high);
      expect(second, isNot(first));
    });
  });
}
