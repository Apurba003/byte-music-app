import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'song.dart';

/// Liked songs, recently played, playlists, downloads, stats and theme,
/// all stored on the device.
class LibraryStore {
  static const _likedKey = 'liked_songs';
  static const _recentKey = 'recent_songs';
  static const _playlistsKey = 'playlists';
  static const _downloadsKey = 'downloads';
  static const _statsKey = 'play_stats';
  static const _accentKey = 'accent_color';
  static const _qualityKey = 'preferred_quality';
  static const _crossfadeKey = 'crossfade_seconds';

  Future<List<Song>> _load(String key) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(key);
    if (raw == null || raw.isEmpty) return [];
    try {
      final list = json.decode(raw) as List;
      return list
          .whereType<Map>()
          .map((e) => Song.fromJson(e.cast<String, dynamic>()))
          .toList();
    } catch (_) {
      return [];
    }
  }

  Future<void> _save(String key, List<Song> songs) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      key,
      json.encode(songs.map((s) => s.toJson()).toList()),
    );
  }

  Future<List<Song>> liked() => _load(_likedKey);
  Future<List<Song>> recent() => _load(_recentKey);
  Future<List<Song>> downloads() => _load(_downloadsKey);

  Future<bool> isLiked(String id) async =>
      (await liked()).any((s) => s.id == id);

  /// Returns true if the song is now liked.
  Future<bool> toggleLike(Song song) async {
    final songs = await liked();
    if (songs.any((s) => s.id == song.id)) {
      songs.removeWhere((s) => s.id == song.id);
      await _save(_likedKey, songs);
      return false;
    }
    songs.insert(0, song);
    await _save(_likedKey, songs);
    return true;
  }

  Future<void> addRecent(Song song) async {
    final songs = await recent();
    songs.removeWhere((s) => s.id == song.id);
    songs.insert(0, song);
    await _save(_recentKey, songs.take(30).toList());
  }

  Future<void> addDownload(Song song) async {
    final songs = await downloads();
    songs.removeWhere((s) => s.id == song.id);
    songs.insert(0, song);
    await _save(_downloadsKey, songs);
  }

  Future<void> removeDownload(String id) async {
    final songs = await downloads();
    songs.removeWhere((s) => s.id == id);
    await _save(_downloadsKey, songs);
  }

  // ---- Playlists ------------------------------------------------------

  Future<Map<String, List<Song>>> playlists() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_playlistsKey);
    if (raw == null || raw.isEmpty) return {};
    try {
      final decoded = json.decode(raw) as Map<String, dynamic>;
      return decoded.map(
        (name, list) => MapEntry(
          name,
          (list as List)
              .whereType<Map>()
              .map((e) => Song.fromJson(e.cast<String, dynamic>()))
              .toList(),
        ),
      );
    } catch (_) {
      return {};
    }
  }

  Future<void> _savePlaylists(Map<String, List<Song>> all) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _playlistsKey,
      json.encode(
        all.map(
          (name, songs) =>
              MapEntry(name, songs.map((s) => s.toJson()).toList()),
        ),
      ),
    );
  }

  Future<void> createPlaylist(String name) async {
    final all = await playlists();
    all.putIfAbsent(name, () => []);
    await _savePlaylists(all);
  }

  Future<void> deletePlaylist(String name) async {
    final all = await playlists();
    all.remove(name);
    await _savePlaylists(all);
  }

  Future<void> addToPlaylist(String name, Song song) async {
    final all = await playlists();
    final list = all.putIfAbsent(name, () => []);
    if (!list.any((s) => s.id == song.id)) list.add(song);
    await _savePlaylists(all);
  }

  Future<void> removeFromPlaylist(String name, String songId) async {
    final all = await playlists();
    all[name]?.removeWhere((s) => s.id == songId);
    await _savePlaylists(all);
  }

  /// Export a playlist as a shareable code (base64 JSON).
  String exportPlaylistCode(String name, List<Song> songs) {
    final payload = {
      'app': 'byte',
      'name': name,
      'songs': songs.map((s) => s.toJson()).toList(),
    };
    return base64.encode(utf8.encode(json.encode(payload)));
  }

  /// Import a playlist code. Returns the playlist name, or null if invalid.
  Future<String?> importPlaylistCode(String code) async {
    try {
      final payload = json.decode(
        utf8.decode(base64.decode(code.trim())),
      ) as Map<String, dynamic>;
      final name = (payload['name'] as String?) ?? 'Imported playlist';
      final songs = ((payload['songs'] as List?) ?? const [])
          .whereType<Map>()
          .map((e) => Song.fromJson(e.cast<String, dynamic>()))
          .toList();
      if (songs.isEmpty) return null;
      final all = await playlists();
      all[name] = songs;
      await _savePlaylists(all);
      return name;
    } catch (_) {
      return null;
    }
  }

  // ---- Stats ----------------------------------------------------------

  Future<void> recordPlay(Song song) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_statsKey);
    final Map<String, dynamic> stats = raw == null
        ? {}
        : json.decode(raw) as Map<String, dynamic>;
    final entry =
        (stats[song.id] as Map?)?.cast<String, dynamic>() ??
        {'count': 0, 'song': song.toJson()};
    entry['count'] = ((entry['count'] as num?)?.toInt() ?? 0) + 1;
    entry['song'] = song.toJson();
    stats[song.id] = entry;
    await prefs.setString(_statsKey, json.encode(stats));
  }

  /// Most-played songs first: (song, playCount).
  Future<List<(Song, int)>> topPlayed() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_statsKey);
    if (raw == null) return [];
    try {
      final stats = json.decode(raw) as Map<String, dynamic>;
      final list = stats.values.whereType<Map>().map((e) {
        final m = e.cast<String, dynamic>();
        return (
          Song.fromJson((m['song'] as Map).cast<String, dynamic>()),
          (m['count'] as num?)?.toInt() ?? 0,
        );
      }).toList()..sort((a, b) => b.$2.compareTo(a.$2));
      return list;
    } catch (_) {
      return [];
    }
  }

  // ---- Theme ----------------------------------------------------------

  Future<int> accentColor() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getInt(_accentKey) ?? 0xFFFF4563;
  }

  Future<void> setAccentColor(int value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_accentKey, value);
  }

  // ---- Playback settings ---------------------------------------------

  /// 0 = Auto, otherwise 320 / 160 / 96 kbps.
  Future<int> preferredQuality() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getInt(_qualityKey) ?? 0;
  }

  Future<void> setPreferredQuality(int value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_qualityKey, value);
  }

  Future<double> crossfadeSeconds() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getDouble(_crossfadeKey) ?? 0;
  }

  Future<void> setCrossfadeSeconds(double value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_crossfadeKey, value);
  }

  // ---- Backup / restore ----------------------------------------------

  /// Whole library as one JSON string (copy/share anywhere).
  Future<String> exportBackup() async {
    final payload = {
      'app': 'byte',
      'backupVersion': 1,
      'owner': 'Apurba Laskar',
      'liked': (await liked()).map((s) => s.toJson()).toList(),
      'recent': (await recent()).map((s) => s.toJson()).toList(),
      'playlists': (await playlists()).map(
        (name, songs) =>
            MapEntry(name, songs.map((s) => s.toJson()).toList()),
      ),
      'accentColor': await accentColor(),
      'preferredQuality': await preferredQuality(),
      'crossfadeSeconds': await crossfadeSeconds(),
    };
    return json.encode(payload);
  }

  /// Restore a backup made by [exportBackup]. Returns a short summary,
  /// or null if the text is not a Byte backup.
  Future<String?> importBackup(String text) async {
    try {
      final payload = json.decode(text.trim()) as Map<String, dynamic>;
      if (payload['app'] != 'byte') return null;
      List<Song> parse(dynamic list) => ((list as List?) ?? const [])
          .whereType<Map>()
          .map((e) => Song.fromJson(e.cast<String, dynamic>()))
          .toList();
      final likedSongs = parse(payload['liked']);
      final recentSongs = parse(payload['recent']);
      await _save(_likedKey, likedSongs);
      await _save(_recentKey, recentSongs);
      final rawPlaylists =
          (payload['playlists'] as Map?)?.cast<String, dynamic>() ?? {};
      final restored = <String, List<Song>>{
        for (final entry in rawPlaylists.entries)
          entry.key: parse(entry.value),
      };
      await _savePlaylists(restored);
      final accent = (payload['accentColor'] as num?)?.toInt();
      if (accent != null) await setAccentColor(accent);
      final quality = (payload['preferredQuality'] as num?)?.toInt();
      if (quality != null) await setPreferredQuality(quality);
      final crossfade = (payload['crossfadeSeconds'] as num?)?.toDouble();
      if (crossfade != null) await setCrossfadeSeconds(crossfade);
      return '${likedSongs.length} liked, ${restored.length} playlists restored';
    } catch (_) {
      return null;
    }
  }
}
