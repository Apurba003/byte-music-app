import 'dart:async';
import 'dart:convert';

import 'package:hive_ce/hive.dart';
import 'package:http/http.dart' as http;

import 'models.dart';
import 'streams.dart';

/// Catalogue playback fallback (all platforms, 2.0.31).
///
/// The Byte web server resolves YouTube streams server-side, but YouTube
/// refuses those requests from the server's addresses (the play call answers
/// 502 "sign in to confirm you're not a bot"), so on the web a tapped song
/// never starts. This asks the JioSaavn catalogue for the same song
/// (matched by title, artist and duration) and plays its direct MP4 audio
/// link, which browsers — including iPhone Safari — play natively with
/// seeking. Android/Windows use it when their own YouTube resolution or
/// stream fails, so one dead service never means "Couldn't play".
///
/// 2.0.31: the third-party catalogue API this used
/// (jiosaavn-api-privatecvc2.vercel.app) died outright — 402
/// DEPLOYMENT_DISABLED, no CORS (live check 22 Dec, Apu's Saiyaara) — and
/// the other public instances hand out stale CDN links that answer 404.
/// So the catalogue is now JioSaavn's own API: direct on Android/Windows,
/// through the Byte web server on web (no CORS there; www.jiosaavn.com is
/// on the proxy allowlist). The old API stays as a second try in case it
/// revives. Every chosen link is range-probed before it is handed out:
/// a dead link is dropped here, not discovered by the player at 0:00.
///
/// 2.0.3 (fetch speed): the catalogue search takes ~1–2 s per query, and
/// the old code ran up to three queries one after another, so a song could
/// wait ~5 s before starting. Now all query variants race in parallel and
/// the first confident match wins, resolved links are cached persistently
/// (Hive → localStorage on web, all qualities from one search), repeat
/// taps share one in-flight search, and the handler prefetches the next
/// queue song while the current one plays.
class WebStreamFallback {
  static const _legacyBase =
      'https://jiosaavn-api-privatecvc2.vercel.app/search/songs';
  static const _officialBase = 'https://www.jiosaavn.com/api.php';
  static const _boxName = 'web_streams';
  static const _ttl = Duration(days: 3);
  final http.Client _c;

  /// Byte web server endpoint (web only): the official catalogue API has
  /// no CORS, so browser calls go through the proxy. Null on
  /// Android/Windows, which call it directly.
  final Uri? proxyEndpoint;

  /// id → quality name → link (one search fills every quality).
  final Map<String, Map<String, String>> _cache = {};

  /// id → catalogue recording identity (matched entry name+artists+
  /// duration). Same recording = several catalogue entries/files, so
  /// the handler compares this, not just the file, before handing a
  /// link to a different song (Apu repeat, 2.0.20).
  final Map<String, String> _matchId = {};

  String? matchIdFor(String id) => _matchId[id];

  /// One in-flight search per song, shared across qualities (2.0.4 QA:
  /// a prefetch at one quality and a tap at another used to race two
  /// whole search rounds for the same song).
  final Map<String, Future<Map<String, String>?>> _inflight = {};
  Box? _box;
  bool _boxTried = false;

  WebStreamFallback({http.Client? client, this.proxyEndpoint})
      : _c = client ?? http.Client();

  /// Opens the persistent cache (best effort; tests/no-Hive just skip it).
  Future<Box?> _openBox() async {
    if (_boxTried) return _box;
    _boxTried = true;
    try {
      _box = Hive.isBoxOpen(_boxName) ? Hive.box(_boxName) : await Hive.openBox(_boxName);
    } catch (_) {
      _box = null;
    }
    return _box;
  }

  /// Warms DNS/TLS/connection to the catalogue so the first tap is fast.
  void warmUp() {
    unawaited(_openBox());
    unawaited(_c
        .get(_officialUrl('a', 1))
        .timeout(const Duration(seconds: 6))
        .then((_) {}, onError: (_) {}));
  }

  Uri _officialUrl(String query, int limit) {
    final target = Uri.parse(_officialBase).replace(queryParameters: {
      '__call': 'search.getResults',
      '_format': 'json',
      '_marker': '0',
      'api_version': '4',
      'ctx': 'web6dot0',
      'q': query,
      'p': '1',
      'n': '$limit',
    });
    final proxy = proxyEndpoint;
    if (proxy == null) return target;
    return proxy.replace(queryParameters: {
      ...proxy.queryParameters,
      'u': target.toString(),
    });
  }

  /// Fire-and-forget resolve so [it] is instant when its turn comes.
  void prefetch(Item it, AudioQuality q) {
    if (it.isLocal || it.isAddon || it.isSmb || it.isDav) return;
    unawaited(urlFor(it, q).then((_) {}, onError: (_) {}));
  }

  /// The link at [q], else the nearest quality at or above it, else the
  /// best there is (2.0.4 QA: the fallback used to take the map's first
  /// entry — the LOWEST quality — when the asked one was missing).
  static String? pickLink(Map<String, String> links, AudioQuality q) {
    for (var i = q.index; i < AudioQuality.values.length; i++) {
      final hit = links[AudioQuality.values[i].name];
      if (hit != null) return hit;
    }
    for (var i = q.index - 1; i >= 0; i--) {
      final hit = links[AudioQuality.values[i].name];
      if (hit != null) return hit;
    }
    return null;
  }

  /// Drops a cached link that failed to play (dead/expired/wrong song),
  /// so the next try searches fresh instead of retrying the same dead
  /// link for 3 days (Apu 18 Dec: kuch song play hi nahi ho raha tha).
  Future<void> invalidate(String id) async {
    _cache.remove(id);
    _matchId.remove(id);
    try {
      final box = await _openBox();
      await box?.delete(id);
    } catch (_) {}
  }

  /// Direct audio URL for [it] at [q], or null when no confident match.
  Future<Uri?> urlFor(Item it, AudioQuality q) async {
    final cached = _cache[it.id];
    if (cached != null) {
      final hit = pickLink(cached, q);
      if (hit != null) return Uri.parse(hit);
    }
    final links = await _inflight.putIfAbsent(it.id, () async {
      try {
        return await _resolve(it);
      } finally {
        _inflight.remove(it.id);
      }
    });
    if (links == null) return null;
    final hit = pickLink(links, q);
    return hit == null ? null : Uri.parse(hit);
  }

  Future<Map<String, String>?> _resolve(Item it) async {
    // Persistent cache from an earlier session.
    final box = await _openBox();
    final saved = box?.get(it.id);
    if (saved is Map) {
      final ts = saved['ts'];
      // v2 = link was range-probed alive before caching (2.0.31).
      // Older entries came from the dead third-party API; their links
      // may be stale 404s, so they are re-searched, not replayed.
      if (saved['v'] == 2 &&
          ts is int &&
          DateTime.now().millisecondsSinceEpoch - ts < _ttl.inMilliseconds) {
        final links = (saved['links'] as Map?)?.map((k, v) => MapEntry('$k', '$v')) ?? {};
        if (links.isNotEmpty) {
          final m = saved['match'];
          if (m is String && m.isNotEmpty) _matchId[it.id] = m;
          _remember(it.id, links);
          return links;
        }
      }
    }

    final clean = cleanTitle(it.title);
    final artists = cleanArtists(it);
    final firstArtist = artists.isEmpty ? '' : artists.first;
    final album = (it.album ?? '').trim();
    // Live catalogue tests (18 Dec, 90 songs): extra words poison the
    // search — "Shayad Love Aaj Kal" and "Lean On Major Lazer" returned
    // nothing/wrong at limit 5-10, while the clean title alone found the
    // song. Channel names as "artist" (T-Series, Sony Music India) poison
    // it too. So: clean title first, clean title + real artist, album.
    // Slowed/lofi uploads: the channel is the "artist" and the real
    // singers sit in the title's pipe segments ("Saiyaara - Slowed +
    // Reverb | Mohit Chauhan | …", channel Kartik Lofi Mp3). Searching
    // the version words or the channel poisons the catalogue (live
    // check 22 Dec: every such query missed), while the base title +
    // pipe artist finds the song at once.
    final base = baseTitle(clean);
    final pipeArtists = titlePipeArtists(it.title);
    final round1 = <String>{
      if (base.isNotEmpty && pipeArtists.isNotEmpty)
        '$base ${pipeArtists.first}',
      if (clean.isNotEmpty && firstArtist.isNotEmpty) '$clean $firstArtist',
      if (clean.isNotEmpty) clean,
      if (base.isNotEmpty && base != clean) base,
      if (clean.isNotEmpty && album.isNotEmpty) '$clean $album',
    }.toList();
    var winner = await _race(it, round1);
    if (winner == null) {
      // Second round, broader: first words of the title, artist + album,
      // and the raw title (some catalogue entries keep the messy name).
      final words = clean.split(' ').where((w) => w.isNotEmpty).toList();
      final round2 = <String>{
        if (words.length > 2) words.take(3).join(' '),
        if (firstArtist.isNotEmpty && album.isNotEmpty) '$firstArtist $album',
        it.title.trim(),
        if (clean.isNotEmpty && artists.length > 1) '$clean ${artists[1]}',
      }.difference(round1.toSet()).toList();
      if (round2.isNotEmpty) winner = await _race(it, round2);
    }
    if (winner == null) return null; // failures retry next time (2.0.1)
    // Bajta hua source verify karke hi chunna (2.0.31): public
    // catalogue instances hand out stale CDN links that answer 404
    // (live check 22 Dec). Probe the best link with a 1 KB range
    // request — the CDN answers CORS *, so this works in the browser
    // too. Proven dead (403/404/410) = no link from this service; the
    // caller then tries the next service at once instead of the
    // player sitting at 0:00. Inconclusive (timeout/network) accepts:
    // the load-failure alternation in the handler is the backstop.
    final links = Map<String, String>.from(winner.links);
    final probeLink = pickLink(links, AudioQuality.high);
    if (probeLink != null && !await _linkAlive(probeLink)) return null;
    _matchId[it.id] = winner.matchId;
    _remember(it.id, links);
    unawaited(box?.put(it.id, {'v': 2, 'ts': DateTime.now().millisecondsSinceEpoch, 'links': links, 'match': winner.matchId}) ?? Future.value());
    return links;
  }

  Future<bool> _linkAlive(String link) async {
    try {
      final res = await _c.get(Uri.parse(link),
          headers: {'Range': 'bytes=0-1023'}).timeout(
          const Duration(milliseconds: 2500));
      return res.statusCode != 403 &&
          res.statusCode != 404 &&
          res.statusCode != 410;
    } catch (_) {
      return true; // couldn't tell — don't veto a maybe-good link
    }
  }

  /// Races query variants in parallel. A strong match (score ≥ 80) wins
  /// the moment it lands; a weaker one waits a short grace period for a
  /// better answer so speed never picks the wrong version.
  Future<({int score, Map<String, String> links, String matchId})?> _race(Item it, List<String> queries) async {
    if (queries.isEmpty) return null;
    final done = Completer<({int score, Map<String, String> links, String matchId})?>();
    var pending = queries.length;
    ({int score, Map<String, String> links, String matchId})? best;
    Timer? grace;
    void finish() {
      grace?.cancel();
      if (!done.isCompleted) done.complete(best);
    }

    for (final query in queries) {
      unawaited(_search(it, query).then((r) {
        pending--;
        if (r != null && (best == null || r.score > best!.score)) best = r;
        if (best != null && best!.score >= 80) {
          finish();
        } else if (pending == 0) {
          finish();
        } else if (best != null) {
          grace ??= Timer(const Duration(milliseconds: 700), finish);
        }
      }));
    }
    // Hard ceiling: never sit silent/stuck on a hung catalogue.
    return done.future.timeout(const Duration(seconds: 10), onTimeout: () => best);
  }

  /// YouTube titles are messy: "Bekhayali (Full Song) Kabir Singh |
  /// Shahid Kapoor | Sachet Tandon", "Song - Artist (Official Video)".
  /// Strip bracketed bits, pipe segments after the first, feat. tails and
  /// video-speak so the catalogue sees the song's real name.
  static String cleanTitle(String raw) {
    var t = raw
        .replaceAll('&quot;', '"')
        .replaceAll('&amp;', '&')
        .replaceAll(RegExp(r'\[[^\]]*\]'), ' ')
        .replaceAll(RegExp(r'\([^)]*\)'), ' ');
    if (t.contains('|')) t = t.split('|').first;
    t = t
        .replaceAll(RegExp(r'\b(feat|ft)\.?\b.*', caseSensitive: false), '')
        .replaceAll(
          RegExp(
            r'\b(official|full song|full video|music video|video song|lyrical|lyrics|audio song|visualizer|hd|4k|8k|with lyrics|jukebox|non stop|nonstop)\b',
            caseSensitive: false,
          ),
          ' ',
        )
        .replaceAll(RegExp(r'\s+'), ' ')
        .replaceAll(RegExp(r'^[\s\-–—:]+|[\s\-–—:]+$'), '')
        .trim();
    return t.isEmpty ? raw.trim() : t;
  }

  /// Real artists only: drop channel/label names and "- Topic" suffixes,
  /// which poison catalogue search when used as the artist.
  static List<String> cleanArtists(Item it) {
    const channels = {
      't series', 'tseries', 'zee music company', 'zee music', 'sony music india',
      'sony music', 'saregama', 'saregama music', 'tips official', 'tips music',
      'venus', 'yrf', 'yash raj films', 'eros now', 'eros now music', 'gaana',
      'jiosaavn', 'wynk music', 'hungama', 'speed records', 'desi music factory',
      'white hill music', 'times music', 'universal music india', 'warner music india',
      'aditya music', 'lahari music', 'think music', 'think music india',
    };
    final out = <String>[];
    for (final a in it.artists) {
      var name = a.name.replaceAll(RegExp(r'\s*-\s*Topic$', caseSensitive: false), '').trim();
      if (name.isEmpty) continue;
      if (channels.contains(_norm(name))) continue;
      if (!out.contains(name)) out.add(name);
    }
    return out;
  }

  void _remember(String id, Map<String, String> links) {
    _cache[id] = links;
    if (_cache.length > 300) _cache.remove(_cache.keys.first);
  }

  /// Title without version words: "Saiyaara - Slowed + Reverb" →
  /// "Saiyaara". The catalogue rarely carries the slowed upload; the
  /// base song is the match that can actually play.
  static String baseTitle(String clean) {
    final t = clean
        .replaceAll(
            RegExp(
                r'\b(slowed|reverb|lofi|lo-fi|remix|cover|karaoke|unplugged|reprise|instrumental|sped up|nightcore|8d audio|bass boosted)\b',
                caseSensitive: false),
            ' ')
        .replaceAll(RegExp(r'[\s\-–—+&]+$'), '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    return t.isEmpty ? clean : t;
  }

  /// Real singers hiding in a YouTube title's pipe segments:
  /// "Saiyaara - Slowed + Reverb | Mohit Chauhan | Taraannum Mallik |
  /// Slowed & Reverb" → [Mohit Chauhan, Taraannum Mallik].
  static List<String> titlePipeArtists(String raw) {
    final parts = raw.split('|');
    if (parts.length < 2) return const [];
    final out = <String>[];
    for (final p in parts.skip(1)) {
      final name = p.trim();
      if (name.isEmpty || name.length > 40) continue;
      final n = _norm(name);
      if (n.isEmpty ||
          n.contains('slowed') ||
          n.contains('reverb') ||
          n.contains('lofi') ||
          n.contains('official') ||
          n.contains('lyrics') ||
          n.contains('video')) continue;
      if (!out.contains(name)) out.add(name);
    }
    return out;
  }

  Future<({int score, Map<String, String> links, String matchId})?> _search(Item it, String query) async {
    // Official catalogue first (own server/direct — no third party to
    // die); the old public API only if the official one answers
    // nothing usable. limit 20: the right version often sits below
    // covers/remixes.
    final official = await _searchAt(it, _officialUrl(query, 10));
    if (official != null) return official;
    return _searchAt(
        it,
        Uri.parse(_legacyBase)
            .replace(queryParameters: {'query': query, 'limit': '10'}));
  }

  Future<({int score, Map<String, String> links, String matchId})?>
      _searchAt(Item it, Uri url) async {
    try {
      final res = await _c.get(url).timeout(const Duration(seconds: 6));
      if (res.statusCode != 200) return null;
      final body = jsonDecode(res.body) as Map;
      // Official shape: {results:[{title, subtitle, more_info:{…}}]}
      // Legacy shape:   {data:{results:[{name, primaryArtists, …}]}}
      final raw = (body['results'] as List? ??
              (body['data'] as Map?)?['results'] as List? ??
              const [])
          .whereType<Map>()
          .toList();
      final results = raw.map(_normalize).whereType<Map>().toList();
      if (results.isEmpty) return null;
      return bestMatch(it, results);
    } catch (_) {
      return null;
    }
  }

  /// One catalogue entry in the legacy field names bestMatch reads.
  /// Official entries carry an encrypted media URL instead of links.
  static Map? _normalize(Map r) {
    if (r['name'] != null) return r; // legacy shape already
    final title = r['title'];
    if (title is! String || title.isEmpty) return null;
    if (r['type'] != null && r['type'] != 'song') return null;
    final info = (r['more_info'] as Map?) ?? const {};
    final enc = info['encrypted_media_url'];
    final links = <Map>[];
    if (enc is String && enc.isNotEmpty) {
      final url = decryptSaavnUrl(enc);
      if (url != null) {
        // Decrypted link is the 96 kbps file; the same file exists at
        // 160/320 by suffix (verified live 22 Dec: range 206, mp4).
        for (final (q, suffix) in [
          ('96kbps', '_96.mp4'),
          ('160kbps', '_160.mp4'),
          ('320kbps', '_320.mp4'),
        ]) {
          links.add({
            'quality': q,
            'link': url.replaceAll(RegExp(r'_\d+\.mp4$'), suffix),
          });
        }
      }
    }
    final subtitle = '${r['subtitle'] ?? ''}';
    return {
      'name': title,
      'primaryArtists': subtitle.split(' - ').first,
      'album': {'name': '${info['album'] ?? ''}'},
      'duration': '${info['duration'] ?? ''}',
      'downloadUrl': links,
    };
  }

  /// Best match with every quality link, or null below the confidence bar.
  static ({int score, Map<String, String> links, String matchId})? bestMatch(Item it, List<Map> results) {
    Map? best;
    var bestScore = 0;
    for (final r in results) {
      final score = matchScore(it, r);
      if (score > bestScore) {
        bestScore = score;
        best = r;
      }
    }
    if (best == null || bestScore < 60) return null;
    final links = <String, String>{};
    for (final l in (best['downloadUrl'] as List? ?? const []).whereType<Map>()) {
      final quality = switch ('${l['quality']}') {
        '96kbps' => AudioQuality.low.name,
        '160kbps' => AudioQuality.normal.name,
        '320kbps' => AudioQuality.high.name,
        _ => null,
      };
      final link = l['link'] as String?;
      if (quality != null && link != null) links[quality] = link;
    }
    if (links.isEmpty) return null;
    final matchId =
        '${_norm(cleanTitle('${best['name'] ?? ''}'))}|${_norm('${best['primaryArtists'] ?? ''}')}|${best['duration'] ?? ''}';
    return (score: bestScore, links: links, matchId: matchId);
  }

  /// Best-matching result's audio link for [q]; null below confidence bar.
  static Uri? pickMatch(Item it, List<Map> results, AudioQuality q) {
    final m = bestMatch(it, results);
    if (m == null) return null;
    final hit = pickLink(m.links, q);
    return hit == null ? null : Uri.tryParse(hit);
  }

  /// 0-100: clean-title match dominates, artist/album/duration confirm,
  /// cover/remix/live versions are penalised unless asked for. Live
  /// failures this fixes: "Señorita" (accent) matched the Hindi Senorita,
  /// Pasoori's only catalogue entries are covers (exact title, wrong
  /// artist, duration off) and scored 35 = silence, messy YouTube titles
  /// scored near 0 against the clean catalogue name.
  static int matchScore(Item it, Map r) {
    final rawTitle = '${r['name'] ?? ''}';
    final title = _norm(cleanTitle(rawTitle));
    final wantTitle = _norm(cleanTitle(it.title));
    if (title.isEmpty || wantTitle.isEmpty) return 0;
    var score = 0;
    var exactTitle = false;
    if (title == wantTitle) {
      score += 60;
      exactTitle = true;
    } else if (title == _norm(baseTitle(cleanTitle(it.title)))) {
      // "Saiyaara" for "Saiyaara - Slowed + Reverb": the base song is
      // the catalogue match; artist/duration below still confirm it.
      score += 55;
    } else if (title.contains(wantTitle) || wantTitle.contains(title)) {
      score += 50;
    } else {
      final a = wantTitle.split(' ').toSet(), b = title.split(' ').toSet();
      final common = a.intersection(b).length;
      if (common == 0) return 0;
      score += (50 * common / a.length).round();
    }
    final artists = _norm('${r['primaryArtists'] ?? ''}');
    // Channel artist + singers named in the title's pipe segments.
    final wantArtists = [
      ...cleanArtists(it),
      ...titlePipeArtists(it.title),
    ].map(_norm).where((a) => a.isNotEmpty).toList();
    // Word-boundary artist match: substring matched "the" in "Other",
    // "Ali" in "Alisha", any Singh for Arijit Singh.
    final artistWords = artists.split(' ').toSet();
    final artistHit = wantArtists.any(
      (a) =>
          artists.contains(a) ||
          a.split(' ').any((w) => w.length > 2 && artistWords.contains(w)),
    );
    if (artistHit) score += 25;
    final albumName = r['album'] is Map ? '${(r['album'] as Map)['name'] ?? ''}' : '${r['album'] ?? ''}';
    final wantAlbum = _norm(cleanTitle(it.album ?? ''));
    if (wantAlbum.isNotEmpty && _norm(cleanTitle(albumName)).contains(wantAlbum)) score += 10;
    final dur = int.tryParse('${r['duration'] ?? ''}');
    var durDiff = 9999;
    if (dur != null && it.durationSec != null) {
      durDiff = (dur - it.durationSec!).abs();
      final wantNormEarly = _norm(it.title);
      // A slowed upload runs longer than the original (Saiyaara
      // 5:35 slowed vs 4:11 original): that ratio confirms the match
      // instead of penalising it as a different song.
      if ((wantNormEarly.contains('slowed') ||
              wantNormEarly.contains('reverb')) &&
          dur < it.durationSec! &&
          dur / it.durationSec! > 0.6) {
        score += 15;
        durDiff = 0;
      } else if (durDiff <= 3) {
        score += 15;
      } else if (durDiff <= 10) {
        score += 8;
      } else if (durDiff > 60) {
        score -= 20;
      } else if (durDiff > 45) {
        score -= 12;
      }
    }
    // Version penalty: a cover/karaoke/remix/live/lofi entry is not the
    // song unless the listener asked for that version by name.
    final versionWords = ['cover', 'karaoke', 'remix', 'reprise', 'unplugged', 'lofi', 'slowed', 'reverb', 'instrumental', 'originally performed', 'live'];
    final candNorm = _norm('$rawTitle $albumName'); // Live/Karaoke often only in album name
    final wantNorm = _norm(it.title);
    for (final v in versionWords) {
      if (candNorm.contains(v) && !wantNorm.contains(v)) {
        score -= 18;
        break;
      }
    }
    // Exact title but a different artist is still better than silence
    // when nothing else exists (Pasoori): floor it at the acceptance
    // bar unless the duration is wildly off, which means another song
    // with the same name (Hindi Senorita vs Shawn Mendes, 38 s off —
    // that one also has the real entry in the same result list, which
    // outscores it, so the floor only ever wins when alone).
    final isKaraokeCover = candNorm.contains('karaoke') ||
        candNorm.contains('originally performed');
    if (exactTitle &&
        !artistHit &&
        !isKaraokeCover &&
        wantArtists.isNotEmpty &&
        durDiff <= 60 &&
        score < 60) {
      score = 60;
    }
    return score;
  }

  /// JioSaavn's encrypted_media_url: DES-ECB, key "38346591", base64.
  /// Pure Dart (no DES in package:crypto); verified against a live
  /// Saiyaara entry 22 Dec. Null when it doesn't decode to a URL.
  static String? decryptSaavnUrl(String enc) {
    try {
      final bytes = base64Decode(enc);
      if (bytes.isEmpty || bytes.length % 8 != 0) return null;
      final out = <int>[];
      for (var i = 0; i < bytes.length; i += 8) {
        out.addAll(_desBlock(bytes.sublist(i, i + 8), decrypt: true));
      }
      // strip PKCS padding
      final pad = out.isEmpty ? 0 : out.last;
      final plain = (pad > 0 && pad <= 8)
          ? out.sublist(0, out.length - pad)
          : out;
      final url = utf8.decode(plain).trim();
      return url.startsWith('http') ? url : null;
    } catch (_) {
      return null;
    }
  }

  static const _desKey = [0x33, 0x38, 0x33, 0x34, 0x36, 0x35, 0x39, 0x31];
  static const _ip = [
    58, 50, 42, 34, 26, 18, 10, 2, 60, 52, 44, 36, 28, 20, 12, 4, //
    62, 54, 46, 38, 30, 22, 14, 6, 64, 56, 48, 40, 32, 24, 16, 8,
    57, 49, 41, 33, 25, 17, 9, 1, 59, 51, 43, 35, 27, 19, 11, 3,
    61, 53, 45, 37, 29, 21, 13, 5, 63, 55, 47, 39, 31, 23, 15, 7,
  ];
  static const _fp = [
    40, 8, 48, 16, 56, 24, 64, 32, 39, 7, 47, 15, 55, 23, 63, 31, //
    38, 6, 46, 14, 54, 22, 62, 30, 37, 5, 45, 13, 53, 21, 61, 29,
    36, 4, 44, 12, 52, 20, 60, 28, 35, 3, 43, 11, 51, 19, 59, 27,
    34, 2, 42, 10, 50, 18, 58, 26, 33, 1, 41, 9, 49, 17, 57, 25,
  ];
  static const _e = [
    32, 1, 2, 3, 4, 5, 4, 5, 6, 7, 8, 9, 8, 9, 10, 11, //
    12, 13, 12, 13, 14, 15, 16, 17, 16, 17, 18, 19, 20, 21, 20, 21,
    22, 23, 24, 25, 24, 25, 26, 27, 28, 29, 28, 29, 30, 31, 32, 1,
  ];
  static const _p = [
    16, 7, 20, 21, 29, 12, 28, 17, 1, 15, 23, 26, 5, 18, 31, 10, //
    2, 8, 24, 14, 32, 27, 3, 9, 19, 13, 30, 6, 22, 11, 4, 25,
  ];
  static const _pc1 = [
    57, 49, 41, 33, 25, 17, 9, 1, 58, 50, 42, 34, 26, 18, //
    10, 2, 59, 51, 43, 35, 27, 19, 11, 3, 60, 52, 44, 36,
    63, 55, 47, 39, 31, 23, 15, 7, 62, 54, 46, 38, 30, 22,
    14, 6, 61, 53, 45, 37, 29, 21, 13, 5, 28, 20, 12, 4,
  ];
  static const _pc2 = [
    14, 17, 11, 24, 1, 5, 3, 28, 15, 6, 21, 10, //
    23, 19, 12, 4, 26, 8, 16, 7, 27, 20, 13, 2,
    41, 52, 31, 37, 47, 55, 30, 40, 51, 45, 33, 48,
    44, 49, 39, 56, 34, 53, 46, 42, 50, 36, 29, 32,
  ];
  static const _shifts = [1, 1, 2, 2, 2, 2, 2, 2, 1, 2, 2, 2, 2, 2, 2, 1];
  static const _sbox = [
    [14, 4, 13, 1, 2, 15, 11, 8, 3, 10, 6, 12, 5, 9, 0, 7, 0, 15, 7, 4, 14, 2, 13, 1, 10, 6, 12, 11, 9, 5, 3, 8, 4, 1, 14, 8, 13, 6, 2, 11, 15, 12, 9, 7, 3, 10, 5, 0, 15, 12, 8, 2, 4, 9, 1, 7, 5, 11, 3, 14, 10, 0, 6, 13],
    [15, 1, 8, 14, 6, 11, 3, 4, 9, 7, 2, 13, 12, 0, 5, 10, 3, 13, 4, 7, 15, 2, 8, 14, 12, 0, 1, 10, 6, 9, 11, 5, 0, 14, 7, 11, 10, 4, 13, 1, 5, 8, 12, 6, 9, 3, 2, 15, 13, 8, 10, 1, 3, 15, 4, 2, 11, 6, 7, 12, 0, 5, 14, 9],
    [10, 0, 9, 14, 6, 3, 15, 5, 1, 13, 12, 7, 11, 4, 2, 8, 13, 7, 0, 9, 3, 4, 6, 10, 2, 8, 5, 14, 12, 11, 15, 1, 13, 6, 4, 9, 8, 15, 3, 0, 11, 1, 2, 12, 5, 10, 14, 7, 1, 10, 13, 0, 6, 9, 8, 7, 4, 15, 14, 3, 11, 5, 2, 12],
    [7, 13, 14, 3, 0, 6, 9, 10, 1, 2, 8, 5, 11, 12, 4, 15, 13, 8, 11, 5, 6, 15, 0, 3, 4, 7, 2, 12, 1, 10, 14, 9, 10, 6, 9, 0, 12, 11, 7, 13, 15, 1, 3, 14, 5, 2, 8, 4, 3, 15, 0, 6, 10, 1, 13, 8, 9, 4, 5, 11, 12, 7, 2, 14],
    [2, 12, 4, 1, 7, 10, 11, 6, 8, 5, 3, 15, 13, 0, 14, 9, 14, 11, 2, 12, 4, 7, 13, 1, 5, 0, 15, 10, 3, 9, 8, 6, 4, 2, 1, 11, 10, 13, 7, 8, 15, 9, 12, 5, 6, 3, 0, 14, 11, 8, 12, 7, 1, 14, 2, 13, 6, 15, 0, 9, 10, 4, 5, 3],
    [12, 1, 10, 15, 9, 2, 6, 8, 0, 13, 3, 4, 14, 7, 5, 11, 10, 15, 4, 2, 7, 12, 9, 5, 6, 1, 13, 14, 0, 11, 3, 8, 9, 14, 15, 5, 2, 8, 12, 3, 7, 0, 4, 10, 1, 13, 11, 6, 4, 3, 2, 12, 9, 5, 15, 10, 11, 14, 1, 7, 6, 0, 8, 13],
    [4, 11, 2, 14, 15, 0, 8, 13, 3, 12, 9, 7, 5, 10, 6, 1, 13, 0, 11, 7, 4, 9, 1, 10, 14, 3, 5, 12, 2, 15, 8, 6, 1, 4, 11, 13, 12, 3, 7, 14, 10, 15, 6, 8, 0, 5, 9, 2, 6, 11, 13, 8, 1, 4, 10, 7, 9, 5, 0, 15, 14, 2, 3, 12],
    [13, 2, 8, 4, 6, 15, 11, 1, 10, 9, 3, 14, 5, 0, 12, 7, 1, 15, 13, 8, 10, 3, 7, 4, 12, 5, 6, 11, 0, 14, 9, 2, 7, 11, 4, 1, 9, 12, 14, 2, 0, 6, 10, 13, 15, 3, 5, 8, 2, 1, 14, 7, 4, 10, 8, 13, 15, 12, 9, 0, 3, 5, 6, 11],
  ];

  // BigInt throughout: Dart web ints are JS numbers, 64-bit DES shifts
  // silently corrupt there (2.0.31 iPhone: decrypt returned null on web
  // while VM tests passed, so every catalogue link was dropped).
  static BigInt _permute(BigInt v, List<int> table, int inBits) {
    var out = BigInt.zero;
    for (final pos in table) {
      out = (out << 1) | ((v >> (inBits - pos)) & BigInt.one);
    }
    return out;
  }

  static List<int> _desBlock(List<int> block, {required bool decrypt}) {
    BigInt toInt(List<int> b) =>
        b.fold(BigInt.zero, (a, x) => (a << 8) | BigInt.from(x & 0xff));
    final mask28 = BigInt.from(0xfffffff);
    final mask32 = BigInt.from(0xffffffff);
    final k56 = _permute(toInt(_desKey), _pc1, 64);
    var c = (k56 >> 28) & mask28;
    var d = k56 & mask28;
    final sub = <BigInt>[];
    for (final s in _shifts) {
      c = ((c << s) | (c >> (28 - s))) & mask28;
      d = ((d << s) | (d >> (28 - s))) & mask28;
      sub.add(_permute((c << 28) | d, _pc2, 56));
    }
    final keys = decrypt ? sub.reversed.toList() : sub;
    final ip = _permute(toInt(block), _ip, 64);
    var l = (ip >> 32) & mask32;
    var r = ip & mask32;
    for (final k in keys) {
      final x = _permute(r, _e, 32) ^ k;
      var sOut = BigInt.zero;
      for (var i = 0; i < 8; i++) {
        final chunk = ((x >> (42 - 6 * i)) & BigInt.from(0x3f)).toInt();
        final row = ((chunk & 0x20) >> 4) | (chunk & 1);
        final col = (chunk >> 1) & 0xf;
        sOut = (sOut << 4) | BigInt.from(_sbox[i][row * 16 + col]);
      }
      final f = _permute(sOut, _p, 32);
      final next = l ^ f;
      l = r;
      r = next;
    }
    final out = _permute((r << 32) | l, _fp, 64);
    return [for (var i = 7; i >= 0; i--) ((out >> (8 * i)) & BigInt.from(0xff)).toInt()];
  }

  static String _norm(String s) {
    var t = s
        .toLowerCase()
        .replaceAll('&quot;', '"')
        .replaceAll('&amp;', '&')
        .replaceAll(RegExp(r'\(from [^)]*\)'), ' ');
    // Fold accents so Señorita == Senorita, MØ == MO.
    const fold = {
      'à': 'a', 'á': 'a', 'â': 'a', 'ä': 'a', 'ã': 'a', 'å': 'a', 'æ': 'ae',
      'è': 'e', 'é': 'e', 'ê': 'e', 'ë': 'e', 'ì': 'i', 'í': 'i', 'î': 'i', 'ï': 'i',
      'ò': 'o', 'ó': 'o', 'ô': 'o', 'ö': 'o', 'õ': 'o', 'ø': 'o', 'œ': 'oe',
      'ù': 'u', 'ú': 'u', 'û': 'u', 'ü': 'u', 'ý': 'y', 'ÿ': 'y', 'ñ': 'n', 'ç': 'c', 'ß': 'ss',
    };
    fold.forEach((k, v) => t = t.replaceAll(k, v));
    return t.replaceAll(RegExp(r'[^a-z0-9 ]'), ' ').replaceAll(RegExp(r'\s+'), ' ').trim();
  }
}
