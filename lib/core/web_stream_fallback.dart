import 'dart:convert';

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
class WebStreamFallback {
  static const _base = 'https://jiosaavn-api-privatecvc2.vercel.app/search/songs';
  final http.Client _c;
  final Map<String, String?> _cache = {};

  WebStreamFallback({http.Client? client}) : _c = client ?? http.Client();

  /// Direct audio URL for [it] at [q], or null when no confident match.
  Future<Uri?> urlFor(Item it, AudioQuality q) async {
    final key = '${it.id}|${q.name}';
    if (_cache.containsKey(key)) {
      final v = _cache[key];
      return v == null ? null : Uri.parse(v);
    }
    Uri? out;
    // 2.0.1: some songs skipped without playing because the first search
    // (title + artist) found no confident match. Retry with the cleaned
    // title alone and a wider result list before giving up.
    final cleanTitle = it.title.replaceAll(RegExp(r'\(from [^)]*\)', caseSensitive: false), '').replaceAll(RegExp(r'\b(feat|ft)\.?\b.*', caseSensitive: false), '').trim();
    final queries = <String>{
      [it.title, if (it.artistLine.isNotEmpty) it.artistLine].join(' '),
      if (cleanTitle.isNotEmpty) cleanTitle,
      if (cleanTitle.isNotEmpty && it.artistLine.isNotEmpty) '$cleanTitle ${it.artistLine.split(',').first}',
    };
    for (final query in queries) {
      try {
        final res = await _c
            .get(Uri.parse(_base).replace(queryParameters: {'query': query, 'limit': '20'}))
            .timeout(const Duration(seconds: 8));
        if (res.statusCode == 200) {
          final data = (jsonDecode(res.body) as Map)['data'] as Map?;
          final results = (data?['results'] as List? ?? const []).whereType<Map>().toList();
          out = pickMatch(it, results, q);
          if (out != null) break;
        }
      } catch (_) {}
    }
    if (out != null) _cache[key] = out.toString(); // failures retry next time (2.0.1)
    if (_cache.length > 200) _cache.remove(_cache.keys.first);
    return out;
  }

  /// Best-matching result's audio link for [q]; null below confidence bar.
  static Uri? pickMatch(Item it, List<Map> results, AudioQuality q) {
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
    final links = (best['downloadUrl'] as List? ?? const []).whereType<Map>().toList();
    if (links.isEmpty) return null;
    String? link;
    final want = switch (q) { AudioQuality.low => '96kbps', AudioQuality.normal => '160kbps', AudioQuality.high => '320kbps' };
    for (final l in links) {
      if (l['quality'] == want) link = l['link'] as String?;
    }
    link ??= links.last['link'] as String?;
    return link == null ? null : Uri.tryParse(link);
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
