import 'dart:convert';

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
    final response = await http
        .get(
          uri,
          headers: {
            'User-Agent': 'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 Chrome/120 Mobile Safari/537.36',
            'Accept': 'application/json',
          },
        )
        .timeout(const Duration(seconds: 20));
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
