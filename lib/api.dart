import 'dart:convert';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:http/http.dart' as http;

import 'song.dart';

/// Minimal client for the JioSaavn unofficial web API.
class SaavnApi {
  static const _base = 'https://www.jiosaavn.com/api.php';

  static Future<List<Song>> search(String query) async {
    final uri = Uri.parse(_base).replace(
      queryParameters: {
        '__call': 'search.getResults',
        '_format': 'json',
        '_marker': '0',
        'api_version': '4',
        'ctx': 'web6dot0',
        'q': query,
        'p': '1',
        'n': '30',
      },
    );
    // Browsers block direct calls to JioSaavn (no CORS headers), so on
    // web we go through a public CORS proxy, trying several in turn.
    final candidates = kIsWeb
        ? <Uri>[
            Uri.parse(
                'https://api.allorigins.win/raw?url=${Uri.encodeComponent(uri.toString())}'),
            Uri.parse(
                'https://api.codetabs.com/v1/proxy?quest=${Uri.encodeComponent(uri.toString())}'),
            Uri.parse(
                'https://corsproxy.io/?url=${Uri.encodeComponent(uri.toString())}'),
            uri,
          ]
        : <Uri>[uri];
    http.Response? response;
    Object? lastError;
    for (final candidate in candidates) {
      try {
        final r = await http.get(candidate, headers: {
          if (!kIsWeb)
            'User-Agent':
                'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 Chrome/120 Mobile Safari/537.36',
          'Accept': 'application/json',
        }).timeout(const Duration(seconds: 20));
        if (r.statusCode == 200 && r.body.contains('results')) {
          response = r;
          break;
        }
        lastError = Exception('Search failed (${r.statusCode})');
      } catch (e) {
        lastError = e;
      }
    }
    if (response == null) {
      throw lastError ?? Exception('Search failed');
    }
    if (response.statusCode != 200) {
      throw Exception('Search failed (${response.statusCode})');
    }
    final decoded = json.decode(response.body) as Map<String, dynamic>;
    final results = (decoded['results'] as List?) ?? const [];
    return results
        .whereType<Map>()
        .map((e) => Song.fromApi(e.cast<String, dynamic>()))
        .where((s) => s.id.isNotEmpty && s.encryptedUrl.isNotEmpty)
        .toList();
  }
}
