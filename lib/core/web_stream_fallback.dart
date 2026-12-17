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
          _remember(it.id, links);
          return links;
        }
      }
    }

    final cleanTitle = it.title
        .replaceAll(RegExp(r'\(from [^)]*\)', caseSensitive: false), '')
        .replaceAll(RegExp(r'\b(feat|ft)\.?\b.*', caseSensitive: false), '')
        .trim();
    final queries = <String>{
      [it.title, if (it.artistLine.isNotEmpty) it.artistLine].join(' '),
      if (cleanTitle.isNotEmpty && it.artistLine.isNotEmpty) '$cleanTitle ${it.artistLine.split(',').first}',
      if (cleanTitle.isNotEmpty) cleanTitle,
    }.toList();

    // Race every variant at once. A strong match (score ≥ 80) is accepted
    // the moment it lands; a weaker one waits a short grace period for a
    // better-scoring answer so speed never picks the wrong version.
    final done = Completer<({int score, Map<String, String> links})?>();
    var pending = queries.length;
    ({int score, Map<String, String> links})? best;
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
    final winner = await done.future;
    if (winner == null) return null; // failures retry next time (2.0.1)
    _remember(it.id, winner.links);
    unawaited(box?.put(it.id, {'ts': DateTime.now().millisecondsSinceEpoch, 'links': winner.links}) ?? Future.value());
    return winner.links;
  }

  void _remember(String id, Map<String, String> links) {
    _cache[id] = links;
    if (_cache.length > 300) _cache.remove(_cache.keys.first);
  }

  Future<({int score, Map<String, String> links})?> _search(Item it, String query) async {
    try {
      final res = await _c
          .get(Uri.parse(_base).replace(queryParameters: {'query': query, 'limit': '10'}))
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
  static ({int score, Map<String, String> links})? bestMatch(Item it, List<Map> results) {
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
    return (score: bestScore, links: links);
  }

  /// Best-matching result's audio link for [q]; null below confidence bar.
  static Uri? pickMatch(Item it, List<Map> results, AudioQuality q) {
    final m = bestMatch(it, results);
    if (m == null) return null;
    final hit = pickLink(m.links, q);
    return hit == null ? null : Uri.tryParse(hit);
  }

  /// 0-100: title words dominate, artist and duration confirm.
  static int matchScore(Item it, Map r) {
    final title = _norm('${r['name'] ?? ''}');
    final wantTitle = _norm(it.title);
    if (title.isEmpty || wantTitle.isEmpty) return 0;
    var score = 0;
    if (title == wantTitle) {
      score += 60;
    } else if (title.contains(wantTitle) || wantTitle.contains(title)) {
      score += 50;
    } else {
      final a = wantTitle.split(' ').toSet(), b = title.split(' ').toSet();
      final common = a.intersection(b).length;
      if (common == 0) return 0;
      score += (50 * common / a.length).round();
    }
    final artists = _norm('${r['primaryArtists'] ?? ''}');
    final wantArtists = it.artists.map((a) => _norm(a.name)).where((a) => a.isNotEmpty);
    if (wantArtists.any((a) => artists.contains(a) || a.split(' ').any((w) => w.length > 2 && artists.contains(w)))) score += 25;
    final dur = int.tryParse('${r['duration'] ?? ''}');
    if (dur != null && it.durationSec != null) {
      final diff = (dur - it.durationSec!).abs();
      if (diff <= 3) {
        score += 15;
      } else if (diff <= 10) {
        score += 8;
      } else if (diff > 45) {
        score -= 25;
      }
    }
    return score;
  }

  static String _norm(String s) => s
      .toLowerCase()
      .replaceAll('&quot;', '"')
      .replaceAll('&amp;', '&')
      .replaceAll(RegExp(r'\(from [^)]*\)'), ' ')
      .replaceAll(RegExp(r'[^a-z0-9 ]'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
}
