import 'dart:async';
import 'dart:convert';

import 'package:hive_ce/hive.dart';
import 'package:http/http.dart' as http;

import 'models.dart';
import 'streams.dart';

/// Web-only playback fallback.
///
/// The Byte web server resolves YouTube streams server-side, but YouTube
/// refuses those requests from the server's addresses (the play call answers
/// 502 after a long wait), so on the web a tapped song never starts. This
/// asks a CORS-enabled JioSaavn catalogue for the same song (matched by
/// title, artist and duration) and plays its direct MP4 audio link, which
/// browsers — including iPhone Safari — play natively with seeking.
/// Android never uses this; its own stream resolution is unchanged.
///
/// 2.0.3 (fetch speed): the catalogue search takes ~1–2 s per query, and
/// the old code ran up to three queries one after another, so a song could
/// wait ~5 s before starting. Now all query variants race in parallel and
/// the first confident match wins, resolved links are cached persistently
/// (Hive → localStorage on web, all qualities from one search), repeat
/// taps share one in-flight search, and the handler prefetches the next
/// queue song while the current one plays.
class WebStreamFallback {
  static const _base = 'https://jiosaavn-api-privatecvc2.vercel.app/search/songs';
  static const _boxName = 'web_streams';
  static const _ttl = Duration(days: 3);
  final http.Client _c;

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

  WebStreamFallback({http.Client? client}) : _c = client ?? http.Client();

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
        .get(Uri.parse(_base).replace(queryParameters: {'query': 'a', 'limit': '1'}))
        .timeout(const Duration(seconds: 6))
        .then((_) {}, onError: (_) {}));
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
      if (ts is int && DateTime.now().millisecondsSinceEpoch - ts < _ttl.inMilliseconds) {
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
    final round1 = <String>{
      if (clean.isNotEmpty && firstArtist.isNotEmpty) '$clean $firstArtist',
      if (clean.isNotEmpty) clean,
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
    _matchId[it.id] = winner.matchId;
    _remember(it.id, winner.links);
    unawaited(box?.put(it.id, {'ts': DateTime.now().millisecondsSinceEpoch, 'links': winner.links, 'match': winner.matchId}) ?? Future.value());
    return winner.links;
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
    return done.future.timeout(const Duration(seconds: 7), onTimeout: () => best);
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

  Future<({int score, Map<String, String> links, String matchId})?> _search(Item it, String query) async {
    try {
      final res = await _c
          // limit 20: the right version often sits below covers/remixes
          // (live test: Lean On original was result #1 of 20 for the clean
          // title, absent from the poisoned query's top 5).
          .get(Uri.parse(_base).replace(queryParameters: {'query': query, 'limit': '20'}))
          .timeout(const Duration(seconds: 5));
      if (res.statusCode != 200) return null;
      final data = (jsonDecode(res.body) as Map)['data'] as Map?;
      final results = (data?['results'] as List? ?? const []).whereType<Map>().toList();
      return bestMatch(it, results);
    } catch (_) {
      return null;
    }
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
    } else if (title.contains(wantTitle) || wantTitle.contains(title)) {
      score += 50;
    } else {
      final a = wantTitle.split(' ').toSet(), b = title.split(' ').toSet();
      final common = a.intersection(b).length;
      if (common == 0) return 0;
      score += (50 * common / a.length).round();
    }
    final artists = _norm('${r['primaryArtists'] ?? ''}');
    final wantArtists = cleanArtists(it).map(_norm).where((a) => a.isNotEmpty).toList();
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
      if (durDiff <= 3) {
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
