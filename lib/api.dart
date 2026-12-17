import 'dart:convert';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:http/http.dart' as http;

import 'song.dart';

/// A browsable card: album, playlist, artist or song from browse/search.
class BrowseItem {
  final String id;
  final String title;
  final String subtitle;
  final String image;

  /// 'album', 'playlist', 'artist' or 'song'.
  final String type;

  /// Present when [type] is 'song' and the item is directly playable.
  final Song? song;

  const BrowseItem({
    required this.id,
    required this.title,
    required this.subtitle,
    required this.image,
    required this.type,
    this.song,
  });

  factory BrowseItem.fromApi(Map<String, dynamic> json) {
    final type = (json['type'] as String?) ?? '';
    var image = (json['image'] as String?) ?? '';
    image = image.replaceAll('150x150', '500x500');
    Song? song;
    if (type == 'song') {
      final parsed = Song.fromApi(json);
      if (parsed.encryptedUrl.isNotEmpty) song = parsed;
    }
    return BrowseItem(
      id: (json['id'] as String?) ?? '',
      title: Song.cleanText(
        (json['title'] as String?) ?? (json['name'] as String?),
      ),
      subtitle: Song.cleanText(json['subtitle'] as String?),
      image: image,
      type: type,
      song: song,
    );
  }
}

/// One titled row on the home screen.
class HomeSection {
  final String title;
  final List<BrowseItem> items;
  const HomeSection(this.title, this.items);
}

/// Client for the JioSaavn unofficial web API.
///
/// Verified calls (2026-12-17): search.getResults, search.getAlbumResults,
/// search.getArtistResults, search.getPlaylistResults,
/// content.getBrowseModules, content.getAlbumDetails, playlist.getDetails,
/// artist.getArtistPageDetails.
class SaavnApi {
  static const _base = 'https://www.jiosaavn.com/api.php';

  static Future<dynamic> _get(Map<String, String> params) async {
    final uri = Uri.parse(_base).replace(
      queryParameters: {
        '_format': 'json',
        '_marker': '0',
        'api_version': '4',
        'ctx': 'web6dot0',
        ...params,
      },
    );
    // Browsers block direct calls to JioSaavn (no CORS headers), so on
    // web we go through a public CORS proxy, trying several in turn.
    final candidates = kIsWeb
        ? <Uri>[
            Uri.parse(
              'https://api.allorigins.win/raw?url=${Uri.encodeComponent(uri.toString())}',
            ),
            Uri.parse(
              'https://api.codetabs.com/v1/proxy?quest=${Uri.encodeComponent(uri.toString())}',
            ),
            Uri.parse(
              'https://corsproxy.io/?url=${Uri.encodeComponent(uri.toString())}',
            ),
            uri,
          ]
        : <Uri>[uri];
    Object? lastError;
    for (final candidate in candidates) {
      try {
        final r = await http
            .get(
              candidate,
              headers: {
                if (!kIsWeb)
                  'User-Agent':
                      'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 Chrome/120 Mobile Safari/537.36',
                'Accept': 'application/json',
              },
            )
            .timeout(const Duration(seconds: 20));
        if (r.statusCode == 200 && r.body.trim().isNotEmpty) {
          return json.decode(r.body);
        }
        lastError = Exception('Request failed (${r.statusCode})');
      } catch (e) {
        lastError = e;
      }
    }
    throw lastError ?? Exception('Request failed');
  }

  static List<Song> _songs(dynamic list) {
    if (list is! List) return const [];
    return list
        .whereType<Map>()
        .map((e) => Song.fromApi(e.cast<String, dynamic>()))
        .where((s) => s.id.isNotEmpty && s.encryptedUrl.isNotEmpty)
        .toList();
  }

  static List<BrowseItem> _items(dynamic list) {
    if (list is! List) return const [];
    return list
        .whereType<Map>()
        .map((e) => BrowseItem.fromApi(e.cast<String, dynamic>()))
        .where((i) => i.id.isNotEmpty && i.title.isNotEmpty)
        .toList();
  }


  // ---- Web: CORS-enabled API (direct JioSaavn has no CORS headers) ----
  static const _webBase = 'https://jiosaavn-api-privatecvc2.vercel.app';

  static Future<dynamic> _webGet(String path) async {
    final r = await http
        .get(Uri.parse('$_webBase$path'),
            headers: {'Accept': 'application/json'})
        .timeout(const Duration(seconds: 20));
    if (r.statusCode != 200) {
      throw Exception('Request failed (${r.statusCode})');
    }
    final decoded = json.decode(r.body);
    return (decoded as Map)['data'];
  }

  static String _webImage(dynamic image) {
    if (image is List && image.isNotEmpty) {
      for (final e in image.reversed) {
        if (e is Map && (e['link'] as String?)?.isNotEmpty == true) {
          return e['link'] as String;
        }
      }
    }
    if (image is String) return image.replaceAll('150x150', '500x500');
    return '';
  }

  static String _webArtists(dynamic artists) {
    if (artists is String) return Song.cleanText(artists);
    if (artists is List) {
      return artists
          .whereType<Map>()
          .map((a) => Song.cleanText(a['name'] as String?))
          .where((n) => n.isNotEmpty)
          .join(', ');
    }
    return '';
  }

  static Song? _webSong(Map<String, dynamic> json) {
    String direct = '';
    final urls = json['downloadUrl'];
    if (urls is List) {
      for (final q in ['320kbps', '160kbps', '96kbps']) {
        for (final e in urls) {
          if (e is Map && e['quality'] == q) {
            direct = (e['link'] as String?) ?? '';
            break;
          }
        }
        if (direct.isNotEmpty) break;
      }
      if (direct.isEmpty && urls.isNotEmpty && urls.last is Map) {
        direct = ((urls.last as Map)['link'] as String?) ?? '';
      }
    }
    if (direct.isEmpty) return null;
    final album = json['album'];
    return Song(
      id: (json['id'] as String?) ?? '',
      title: Song.cleanText((json['name'] as String?) ?? (json['title'] as String?)),
      artist: _webArtists(json['primaryArtists']),
      album: album is Map
          ? Song.cleanText(album['name'] as String?)
          : Song.cleanText(album as String?),
      image: _webImage(json['image']),
      durationSeconds: int.tryParse((json['duration'] ?? '0').toString()) ?? 0,
      encryptedUrl: '',
      directUrl: direct,
    );
  }

  static List<Song> _webSongs(dynamic list) {
    if (list is! List) return const [];
    return list
        .whereType<Map>()
        .map((e) => _webSong(e.cast<String, dynamic>()))
        .whereType<Song>()
        .where((s) => s.id.isNotEmpty)
        .toList();
  }

  static BrowseItem _webItem(Map<String, dynamic> json, String type) {
    final song = type == 'song' ? _webSong(json) : null;
    var subtitle = Song.cleanText(json['subtitle'] as String?);
    if (subtitle.isEmpty) subtitle = _webArtists(json['primaryArtists']);
    if (subtitle.isEmpty && json['songCount'] != null) {
      subtitle = '${json['songCount']} songs';
    }
    if (subtitle.isEmpty && json['year'] != null) {
      subtitle = '${json['year']}';
    }
    return BrowseItem(
      id: (json['id'] as String?) ?? '',
      title: Song.cleanText(
          (json['name'] as String?) ?? (json['title'] as String?)),
      subtitle: subtitle,
      image: _webImage(json['image']),
      type: type,
      song: song,
    );
  }

  static List<BrowseItem> _webItems(dynamic list, String type) {
    if (list is! List) return const [];
    return list
        .whereType<Map>()
        .map((e) => _webItem(e.cast<String, dynamic>(), type))
        .where((i) => i.id.isNotEmpty && i.title.isNotEmpty)
        .where((i) => type != 'song' || i.song != null)
        .toList();
  }

  static Future<List<Song>> _webSearchSongs(String query) async {
    final data = await _webGet(
        '/search/songs?query=${Uri.encodeQueryComponent(query)}&limit=30');
    return _webSongs((data as Map)['results']);
  }

  static Future<List<BrowseItem>> _webSearchItems(
      String kind, String query, String type) async {
    final data = await _webGet(
        '/search/$kind?query=${Uri.encodeQueryComponent(query)}&limit=30');
    return _webItems((data as Map)['results'], type);
  }

  static Future<List<HomeSection>> _webHomeSections() async {
    final data = await _webGet('/modules?language=hindi') as Map;
    final sections = <HomeSection>[];
    final trending = data['trending'];
    if (trending is Map) {
      // Module songs have no downloadUrl; fetch full song details by id.
      var songs = <BrowseItem>[];
      final rawSongs = trending['songs'];
      if (rawSongs is List && rawSongs.isNotEmpty) {
        final ids = rawSongs
            .whereType<Map>()
            .map((e) => e['id'] as String?)
            .whereType<String>()
            .join(',');
        try {
          final detail = await _webGet('/songs?id=$ids');
          songs = _webItems(detail, 'song');
        } catch (_) {}
      }
      if (songs.isNotEmpty) sections.add(HomeSection('Trending now', songs));
      final albums = _webItems(trending['albums'], 'album');
      if (albums.isNotEmpty) {
        sections.add(HomeSection('Trending albums', albums));
      }
    }
    final charts = _webItems(data['charts'], 'playlist');
    if (charts.isNotEmpty) sections.add(HomeSection('Charts', charts));
    final albums = _webItems(
        (data['albums'] as List?)
            ?.where((e) => e is Map && e['type'] == 'album')
            .toList(),
        'album');
    if (albums.isNotEmpty) sections.add(HomeSection('New releases', albums));
    final playlists = _webItems(data['playlists'], 'playlist');
    if (playlists.isNotEmpty) {
      sections.add(HomeSection('Top playlists', playlists));
    }
    if (sections.isEmpty) throw Exception('Empty home modules');
    return sections;
  }

  static Future<List<Song>> search(String query) async {
    if (kIsWeb) return _webSearchSongs(query);
    final decoded = await _get({
      '__call': 'search.getResults',
      'q': query,
      'p': '1',
      'n': '30',
    });
    return _songs((decoded as Map)['results']);
  }

  static Future<List<BrowseItem>> searchAlbums(String query) async {
    if (kIsWeb) return _webSearchItems('albums', query, 'album');
    final decoded = await _get({
      '__call': 'search.getAlbumResults',
      'q': query,
      'p': '1',
      'n': '30',
    });
    return _items((decoded as Map)['results']);
  }

  static Future<List<BrowseItem>> searchArtists(String query) async {
    if (kIsWeb) return _webSearchItems('artists', query, 'artist');
    final decoded = await _get({
      '__call': 'search.getArtistResults',
      'q': query,
      'p': '1',
      'n': '30',
    });
    return _items((decoded as Map)['results'])
        .map(
          (i) => BrowseItem(
            id: i.id,
            title: i.title,
            subtitle: i.subtitle.isEmpty ? 'Artist' : i.subtitle,
            image: i.image,
            type: 'artist',
          ),
        )
        .toList();
  }

  static Future<List<BrowseItem>> searchPlaylists(String query) async {
    if (kIsWeb) return _webSearchItems('playlists', query, 'playlist');
    final decoded = await _get({
      '__call': 'search.getPlaylistResults',
      'q': query,
      'p': '1',
      'n': '30',
    });
    return _items((decoded as Map)['results']);
  }

  /// Home sections: trending, charts, new releases, top playlists.
  /// Falls back to curated searches if browse modules fail.
  static Future<List<HomeSection>> homeSections() async {
    if (kIsWeb) {
      try {
        return await _webHomeSections();
      } catch (_) {
        final trending = await search('top hindi hits 2026');
        return [
          HomeSection(
            'Trending now',
            trending
                .map((s) => BrowseItem(
                    id: s.id,
                    title: s.title,
                    subtitle: s.artist,
                    image: s.image,
                    type: 'song',
                    song: s))
                .toList(),
          ),
        ];
      }
    }
    try {
      final decoded = await _get({'__call': 'content.getBrowseModules'});
      final map = decoded as Map;
      final sections = <HomeSection>[];
      void add(String key, String title) {
        final items = _items(map[key])
            .where(
              (i) =>
                  i.type == 'album' ||
                  i.type == 'playlist' ||
                  (i.type == 'song' && i.song != null),
            )
            .toList();
        if (items.isNotEmpty) sections.add(HomeSection(title, items));
      }

      add('new_trending', 'Trending now');
      add('charts', 'Charts');
      add('new_albums', 'New releases');
      add('top_playlists', 'Top playlists');
      if (sections.isNotEmpty) return sections;
      throw Exception('Empty browse modules');
    } catch (_) {
      final trending = await search('top hindi hits 2026');
      final sections = <HomeSection>[
        HomeSection(
          'Trending now',
          trending
              .map(
                (s) => BrowseItem(
                  id: s.id,
                  title: s.title,
                  subtitle: s.artist,
                  image: s.image,
                  type: 'song',
                  song: s,
                ),
              )
              .toList(),
        ),
      ];
      try {
        final playlists = await searchPlaylists('top hindi');
        if (playlists.isNotEmpty) {
          sections.add(HomeSection('Top playlists', playlists));
        }
      } catch (_) {}
      return sections;
    }
  }

  static Future<List<Song>> albumSongs(String albumId) async {
    if (kIsWeb) {
      final data = await _webGet('/albums?id=$albumId');
      return _webSongs((data as Map)['songs']);
    }
    final decoded = await _get({
      '__call': 'content.getAlbumDetails',
      'albumid': albumId,
    });
    return _songs((decoded as Map)['list']);
  }

  static Future<List<Song>> playlistSongs(String playlistId) async {
    if (kIsWeb) {
      final data = await _webGet('/playlists?id=$playlistId');
      return _webSongs((data as Map)['songs']);
    }
    final decoded = await _get({
      '__call': 'playlist.getDetails',
      'listid': playlistId,
    });
    return _songs((decoded as Map)['list']);
  }

  /// Artist top songs + top albums.
  static Future<({List<Song> topSongs, List<BrowseItem> topAlbums})>
  artistPage(String artistId) async {
    if (kIsWeb) {
      final songsData = await _webGet('/artists/$artistId/songs?page=1');
      var albums = <BrowseItem>[];
      try {
        final albumsData = await _webGet('/artists/$artistId/albums?page=1');
        albums = _webItems((albumsData as Map)['results'], 'album');
      } catch (_) {}
      return (
        topSongs: _webSongs((songsData as Map)['results']),
        topAlbums: albums,
      );
    }
    final decoded = await _get({
      '__call': 'artist.getArtistPageDetails',
      'artistId': artistId,
    });
    final map = decoded as Map;
    return (
      topSongs: _songs(map['topSongs']),
      topAlbums: _items(map['topAlbums']),
    );
  }
}
