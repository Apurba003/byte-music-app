import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'api.dart';
import 'globals.dart';
import 'song.dart';

/// Download a song for offline playback. Returns true on success.
Future<bool> downloadSong(BuildContext context, Song song) async {
  final messenger = ScaffoldMessenger.of(context);
  if (song.localPath != null) {
    messenger.showSnackBar(const SnackBar(content: Text('Already downloaded')));
    return true;
  }
  messenger.showSnackBar(
    SnackBar(content: Text('Downloading "${song.title}"...')),
  );
  try {
    final url = song.streamUrl(160);
    if (url.isEmpty) throw Exception('No stream URL');
    final response = await http
        .get(
          Uri.parse(url),
          headers: {'User-Agent': 'Mozilla/5.0 (Linux; Android 13)'},
        )
        .timeout(const Duration(minutes: 3));
    if (response.statusCode != 200 || response.bodyBytes.length < 10000) {
      throw Exception('Download failed (${response.statusCode})');
    }
    final dir = await getApplicationDocumentsDirectory();
    final folder = Directory('${dir.path}/downloads');
    await folder.create(recursive: true);
    final file = File('${folder.path}/${song.id}.mp4');
    await file.writeAsBytes(response.bodyBytes);
    await store.addDownload(song.copyWith(localPath: file.path));
    messenger.showSnackBar(
      const SnackBar(content: Text('Downloaded. Find it in Library.')),
    );
    return true;
  } catch (_) {
    messenger.showSnackBar(
      const SnackBar(
        content: Text('Download failed. Check internet and retry.'),
      ),
    );
    return false;
  }
}

Future<void> showAddToPlaylist(BuildContext context, Song song) async {
  final playlists = await store.playlists();
  if (!context.mounted) return;
  await showModalBottomSheet<void>(
    context: context,
    builder: (sheetContext) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const ListTile(title: Text('Add to playlist')),
          for (final name in playlists.keys)
            ListTile(
              leading: const Icon(Icons.queue_music),
              title: Text(name),
              onTap: () async {
                await store.addToPlaylist(name, song);
                if (sheetContext.mounted) Navigator.pop(sheetContext);
                if (context.mounted) {
                  ScaffoldMessenger.of(context)
                      .showSnackBar(SnackBar(content: Text('Added to $name')));
                }
              },
            ),
          ListTile(
            leading: const Icon(Icons.add),
            title: const Text('New playlist'),
            onTap: () async {
              Navigator.pop(sheetContext);
              final name = await _askText(context, 'New playlist', 'Name');
              if (name == null || name.trim().isEmpty) return;
              await store.createPlaylist(name.trim());
              await store.addToPlaylist(name.trim(), song);
              if (context.mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text('Added to ${name.trim()}')),
                );
              }
            },
          ),
        ],
      ),
    ),
  );
}

Future<void> showSongMenu(BuildContext context, Song song) async {
  final liked = await store.isLiked(song.id);
  if (!context.mounted) return;
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    builder: (sheetContext) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            leading: song.image.isEmpty
                ? const Icon(Icons.music_note)
                : ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: Image.network(
                      song.image,
                      width: 48,
                      height: 48,
                      fit: BoxFit.cover,
                    ),
                  ),
            title: Text(song.title),
            subtitle: Text(song.artist),
          ),
          const Divider(height: 1),
          ListTile(
            leading: const Icon(Icons.skip_next),
            title: const Text('Play next'),
            onTap: () {
              Navigator.pop(sheetContext);
              audioHandler.playNext(song);
            },
          ),
          ListTile(
            leading: const Icon(Icons.queue_music),
            title: const Text('Add to queue'),
            onTap: () {
              Navigator.pop(sheetContext);
              audioHandler.addToQueue(song);
            },
          ),
          ListTile(
            leading: Icon(liked ? Icons.favorite : Icons.favorite_border),
            title: Text(liked ? 'Remove from liked' : 'Like'),
            onTap: () async {
              await store.toggleLike(song);
              if (sheetContext.mounted) Navigator.pop(sheetContext);
            },
          ),
          ListTile(
            leading: const Icon(Icons.playlist_add),
            title: const Text('Add to playlist'),
            onTap: () {
              Navigator.pop(sheetContext);
              showAddToPlaylist(context, song);
            },
          ),
          ListTile(
            leading: const Icon(Icons.download),
            title: const Text('Download for offline'),
            onTap: () {
              Navigator.pop(sheetContext);
              downloadSong(context, song);
            },
          ),
          ListTile(
            leading: const Icon(Icons.share),
            title: const Text('Share song'),
            onTap: () async {
              Navigator.pop(sheetContext);
              await Clipboard.setData(
                ClipboardData(
                  text:
                      '${song.title} - ${song.artist}\n'
                      'Listen on Byte by Apurba Laskar: '
                      'https://apurba003.github.io/byte-music-app/',
                ),
              );
              if (context.mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('Song text copied to share')),
                );
              }
            },
          ),
          ListTile(
            leading: const Icon(Icons.lyrics),
            title: const Text('Lyrics'),
            onTap: () {
              Navigator.pop(sheetContext);
              Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => LyricsPage(song: song)),
              );
            },
          ),
        ],
      ),
    ),
  );
}

/// Reusable song row with menu button + long-press menu (old Byte style).
class SongTile extends StatelessWidget {
  final List<Song> songs;
  final int index;
  final Widget? trailing;
  const SongTile({
    super.key,
    required this.songs,
    required this.index,
    this.trailing,
  });

  @override
  Widget build(BuildContext context) {
    final song = songs[index];
    return StreamBuilder<dynamic>(
      stream: audioHandler.mediaItem,
      builder: (context, snapshot) {
        final isCurrent = audioHandler.currentSong?.id == song.id;
        return ListTile(
          leading: ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: song.image.isEmpty
                ? Container(
                    width: 52,
                    height: 52,
                    color: const Color(0xFF252224),
                    child: const Icon(Icons.music_note),
                  )
                : Image.network(
                    song.image,
                    width: 52,
                    height: 52,
                    fit: BoxFit.cover,
                    errorBuilder: (_, __, ___) => Container(
                      width: 52,
                      height: 52,
                      color: const Color(0xFF252224),
                      child: const Icon(Icons.music_note),
                    ),
                  ),
          ),
          title: Text(
            song.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 16,
              letterSpacing: -0.2,
              color: isCurrent ? const Color(0xFFFF5C78) : null,
              fontWeight: isCurrent ? FontWeight.w700 : FontWeight.w400,
            ),
          ),
          subtitle: Text(
            song.artist,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 14, color: Color(0xFF98989F)),
          ),
          trailing:
              trailing ??
              IconButton(
                icon: const Icon(Icons.more_vert),
                onPressed: () => showSongMenu(context, song),
              ),
          onTap: () => audioHandler.playSongs(songs, index),
          onLongPress: () => showSongMenu(context, song),
        );
      },
    );
  }
}

/// Current queue: tap to jump, remove, clear.
class QueuePage extends StatefulWidget {
  const QueuePage({super.key});
  @override
  State<QueuePage> createState() => _QueuePageState();
}

class _QueuePageState extends State<QueuePage> {
  @override
  Widget build(BuildContext context) {
    final songs = audioHandler.queueSongs;
    final current = audioHandler.currentIndex;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Queue'),
        actions: [
          IconButton(
            icon: const Icon(Icons.clear_all),
            tooltip: 'Clear queue',
            onPressed: songs.length <= 1
                ? null
                : () => setState(audioHandler.clearQueue),
          ),
        ],
      ),
      body: songs.isEmpty
          ? const Center(child: Text('Queue is empty. Play a song first.'))
          : ListView.builder(
              itemCount: songs.length,
              itemBuilder: (context, i) {
                final song = songs[i];
                final isCurrent = i == current;
                return ListTile(
                  leading: Icon(
                    isCurrent ? Icons.graphic_eq : Icons.music_note,
                    color: isCurrent ? const Color(0xFFFF5C78) : null,
                  ),
                  title: Text(
                    song.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontWeight: isCurrent
                          ? FontWeight.w700
                          : FontWeight.w400,
                      color: isCurrent ? const Color(0xFFFF5C78) : null,
                    ),
                  ),
                  subtitle: Text(
                    song.artist,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  trailing: isCurrent
                      ? const Text('Playing')
                      : IconButton(
                          icon: const Icon(Icons.close),
                          tooltip: 'Remove from queue',
                          onPressed: () =>
                              setState(() => audioHandler.removeFromQueue(i)),
                        ),
                  onTap: () async {
                    await audioHandler.jumpToQueueIndex(i);
                    if (mounted) setState(() {});
                  },
                  onLongPress: () => showSongMenu(context, song),
                );
              },
            ),
    );
  }
}

/// Album / playlist detail: songs, play all, shuffle play.
class CollectionPage extends StatefulWidget {
  final BrowseItem item;
  const CollectionPage({super.key, required this.item});
  @override
  State<CollectionPage> createState() => _CollectionPageState();
}

class _CollectionPageState extends State<CollectionPage> {
  List<Song> _songs = [];
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final songs = widget.item.type == 'album'
          ? await SaavnApi.albumSongs(widget.item.id)
          : await SaavnApi.playlistSongs(widget.item.id);
      if (mounted) {
        setState(() {
          _songs = songs;
          _loading = false;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = 'Could not load songs. Check internet and retry.';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    return Scaffold(
      appBar: AppBar(title: Text(item.title)),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
          ? Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(_error!),
                  const SizedBox(height: 12),
                  ElevatedButton(
                    onPressed: () {
                      setState(() {
                        _loading = true;
                        _error = null;
                      });
                      _load();
                    },
                    child: const Text('Retry'),
                  ),
                ],
              ),
            )
          : ListView(
              padding: const EdgeInsets.only(bottom: 24),
              children: [
                if (item.image.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.all(20),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(16),
                      child: Image.network(
                        item.image,
                        height: 260,
                        fit: BoxFit.cover,
                      ),
                    ),
                  ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        item.title,
                        style: const TextStyle(
                          fontSize: 22,
                          fontWeight: FontWeight.w800,
                          letterSpacing: -0.4,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '${item.subtitle} · ${_songs.length} songs',
                        style: const TextStyle(color: Color(0xFF98989F)),
                      ),
                      const SizedBox(height: 16),
                      Row(
                        children: [
                          Expanded(
                            child: FilledButton.icon(
                              icon: const Icon(Icons.play_arrow),
                              label: const Text('Play all'),
                              onPressed: _songs.isEmpty
                                  ? null
                                  : () => audioHandler.playSongs(_songs, 0),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: OutlinedButton.icon(
                              icon: const Icon(Icons.shuffle),
                              label: const Text('Shuffle'),
                              onPressed: _songs.isEmpty
                                  ? null
                                  : () async {
                                      final shuffled = List.of(_songs)
                                        ..shuffle();
                                      await audioHandler.playSongs(
                                        shuffled,
                                        0,
                                      );
                                    },
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                for (var i = 0; i < _songs.length; i++)
                  SongTile(songs: _songs, index: i),
              ],
            ),
    );
  }
}

/// Artist page: top songs + top albums.
class ArtistPage extends StatefulWidget {
  final BrowseItem item;
  const ArtistPage({super.key, required this.item});
  @override
  State<ArtistPage> createState() => _ArtistPageState();
}

class _ArtistPageState extends State<ArtistPage> {
  List<Song> _topSongs = [];
  List<BrowseItem> _topAlbums = [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final page = await SaavnApi.artistPage(widget.item.id);
      if (mounted) {
        setState(() {
          _topSongs = page.topSongs;
          _topAlbums = page.topAlbums;
          _loading = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    return Scaffold(
      appBar: AppBar(title: Text(item.title)),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.only(bottom: 24),
              children: [
                const SizedBox(height: 20),
                Center(
                  child: CircleAvatar(
                    radius: 64,
                    backgroundColor: const Color(0xFF252224),
                    backgroundImage: item.image.isEmpty
                        ? null
                        : NetworkImage(item.image),
                    child: item.image.isEmpty
                        ? const Icon(Icons.person, size: 56)
                        : null,
                  ),
                ),
                const SizedBox(height: 14),
                Text(
                  item.title,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontSize: 26,
                    fontWeight: FontWeight.w800,
                    letterSpacing: -0.5,
                  ),
                ),
                if (item.subtitle.isNotEmpty)
                  Text(
                    item.subtitle,
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Color(0xFF98989F)),
                  ),
                const SizedBox(height: 20),
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 16),
                  child: Text(
                    'Top songs',
                    style: TextStyle(
                      fontSize: 19,
                      fontWeight: FontWeight.w700,
                      letterSpacing: -0.3,
                    ),
                  ),
                ),
                if (_topSongs.isEmpty)
                  const ListTile(subtitle: Text('No songs found')),
                for (var i = 0; i < _topSongs.length; i++)
                  SongTile(songs: _topSongs, index: i),
                if (_topAlbums.isNotEmpty) ...[
                  const SizedBox(height: 16),
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 16),
                    child: Text(
                      'Top albums',
                      style: TextStyle(
                        fontSize: 19,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -0.3,
                      ),
                    ),
                  ),
                  SizedBox(
                    height: 190,
                    child: ListView.builder(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.all(12),
                      itemCount: _topAlbums.length,
                      itemBuilder: (context, i) =>
                          BrowseCard(item: _topAlbums[i]),
                    ),
                  ),
                ],
              ],
            ),
    );
  }
}

/// Horizontal shelf card for album/playlist/artist/song.
class BrowseCard extends StatelessWidget {
  final BrowseItem item;
  const BrowseCard({super.key, required this.item});

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 140,
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: () {
          if (item.type == 'song' && item.song != null) {
            audioHandler.playSongs([item.song!], 0);
          } else if (item.type == 'artist') {
            Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => ArtistPage(item: item)),
            );
          } else {
            Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => CollectionPage(item: item)),
            );
          }
        },
        onLongPress: item.song == null
            ? null
            : () => showSongMenu(context, item.song!),
        child: Padding(
          padding: const EdgeInsets.only(right: 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(
                  item.type == 'artist' ? 70 : 14,
                ),
                child: item.image.isEmpty
                    ? Container(
                        width: 128,
                        height: 128,
                        color: const Color(0xFF252224),
                        child: const Icon(Icons.music_note, size: 44),
                      )
                    : Image.network(
                        item.image,
                        width: 128,
                        height: 128,
                        fit: BoxFit.cover,
                        errorBuilder: (_, __, ___) => Container(
                          width: 128,
                          height: 128,
                          color: const Color(0xFF252224),
                          child: const Icon(Icons.music_note, size: 44),
                        ),
                      ),
              ),
              const SizedBox(height: 8),
              Text(
                item.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                ),
              ),
              Text(
                item.subtitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 13,
                  color: Color(0xFF98989F),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

Future<String?> _askText(
  BuildContext context,
  String title,
  String hint, {
  bool multiline = false,
}) async {
  final controller = TextEditingController();
  final result = await showDialog<String>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text(title),
      content: TextField(
        controller: controller,
        autofocus: true,
        decoration: InputDecoration(hintText: hint),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialogContext),
          child: const Text('Cancel'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(dialogContext, controller.text),
          child: const Text('OK'),
        ),
      ],
    ),
  );
  controller.dispose();
  return result;
}

/// Lyrics from LRCLIB (free, no key needed).
class LyricsPage extends StatefulWidget {
  final Song song;
  const LyricsPage({super.key, required this.song});

  @override
  State<LyricsPage> createState() => _LyricsPageState();
}

class _LyricsPageState extends State<LyricsPage> {
  String? _lyrics;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  String _cleanTitle(String title) => title
      .replaceAll(RegExp(r'\(From.*?\)', caseSensitive: false), '')
      .replaceAll(RegExp(r'\[.*?\]'), '')
      .trim();

  Future<void> _load() async {
    try {
      final uri = Uri.parse('https://lrclib.net/api/get').replace(
        queryParameters: {
          'artist_name': widget.song.artist.split(',').first.trim(),
          'track_name': _cleanTitle(widget.song.title),
          if (widget.song.album.isNotEmpty) 'album_name': widget.song.album,
          if (widget.song.durationSeconds > 0)
            'duration': '${widget.song.durationSeconds}',
        },
      );
      var response = await http
          .get(
            uri,
            headers: {'User-Agent': 'Byte Music App (github.com/Apurba003)'},
          )
          .timeout(const Duration(seconds: 15));
      if (response.statusCode != 200) {
        final searchUri = Uri.parse('https://lrclib.net/api/search').replace(
          queryParameters: {
            'q': '${_cleanTitle(widget.song.title)} ${widget.song.artist}',
          },
        );
        response = await http
            .get(
              searchUri,
              headers: {'User-Agent': 'Byte Music App (github.com/Apurba003)'},
            )
            .timeout(const Duration(seconds: 15));
        if (response.statusCode == 200) {
          final list = json.decode(response.body) as List;
          if (list.isNotEmpty) {
            final first = (list.first as Map).cast<String, dynamic>();
            if (mounted) {
              setState(() {
                _lyrics =
                    (first['plainLyrics'] as String?) ??
                    'Lyrics not found for this song.';
                _loading = false;
              });
            }
            return;
          }
        }
        throw Exception('not found');
      }
      final decoded = json.decode(response.body) as Map<String, dynamic>;
      if (mounted) {
        setState(() {
          _lyrics =
              (decoded['plainLyrics'] as String?) ??
              'Lyrics not found for this song.';
          _loading = false;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _lyrics = 'Lyrics not found for this song.';
          _loading = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text('Lyrics - ${widget.song.title}')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: Text(
                _lyrics ?? '',
                style: const TextStyle(fontSize: 17, height: 1.7),
              ),
            ),
    );
  }
}

/// User playlists with share/import by code.
class PlaylistsPage extends StatefulWidget {
  const PlaylistsPage({super.key});

  @override
  State<PlaylistsPage> createState() => _PlaylistsPageState();
}

class _PlaylistsPageState extends State<PlaylistsPage> {
  Map<String, List<Song>> _playlists = {};

  /// Paste a list like "Tum Hi Ho - Arijit Singh" (one song per line,
  /// CSV/TXT style). Each line is searched and the first match is added.
  Future<void> _importFromText(BuildContext context) async {
    final name = await _askText(context, 'Import playlist', 'Playlist name');
    if (name == null || name.trim().isEmpty || !context.mounted) return;
    final text = await _askText(
      context,
      'Paste song list',
      'One song per line:\nTum Hi Ho - Arijit Singh\nKesariya - Arijit Singh',
      multiline: true,
    );
    if (text == null || text.trim().isEmpty || !context.mounted) return;
    final lines = text
        .split(RegExp(r'[\n;]'))
        .map((l) => l.trim().replaceAll(',', ' '))
        .where((l) => l.isNotEmpty)
        .take(50)
        .toList();
    if (lines.isEmpty) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Searching ${lines.length} songs...')),
    );
    final found = <Song>[];
    for (final line in lines) {
      try {
        final results = await SaavnApi.search(line.replaceAll(' - ', ' '));
        if (results.isNotEmpty) found.add(results.first);
      } catch (_) {}
    }
    if (!context.mounted) return;
    if (found.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('No songs found from that list')),
      );
      return;
    }
    await store.createPlaylist(name.trim());
    for (final song in found) {
      await store.addToPlaylist(name.trim(), song);
    }
    _refresh();
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Imported ${found.length}/${lines.length} songs into "${name.trim()}"',
          ),
        ),
      );
    }
  }

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    final all = await store.playlists();
    if (mounted) setState(() => _playlists = all);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: _playlists.isEmpty
          ? const Center(
              child: Text(
                'No playlists yet.\nLong-press a song to add it to a playlist.',
                textAlign: TextAlign.center,
              ),
            )
          : ListView(
              padding: const EdgeInsets.only(bottom: 90),
              children: [
                for (final entry in _playlists.entries)
                  ListTile(
                    leading: const Icon(Icons.queue_music, size: 36),
                    title: Text(entry.key),
                    subtitle: Text('${entry.value.length} songs'),
                    trailing: PopupMenuButton<String>(
                      onSelected: (action) async {
                        if (action == 'share') {
                          final code = store.exportPlaylistCode(
                            entry.key,
                            entry.value,
                          );
                          await Clipboard.setData(ClipboardData(text: code));
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text(
                                  'Playlist code copied. Share it with anyone.',
                                ),
                              ),
                            );
                          }
                        } else if (action == 'delete') {
                          await store.deletePlaylist(entry.key);
                          _refresh();
                        }
                      },
                      itemBuilder: (_) => const [
                        PopupMenuItem(
                          value: 'share',
                          child: Text('Copy share code'),
                        ),
                        PopupMenuItem(value: 'delete', child: Text('Delete')),
                      ],
                    ),
                    onTap: () => Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (_) => PlaylistDetailPage(
                          name: entry.key,
                          songs: entry.value,
                        ),
                      ),
                    ).then((_) => _refresh()),
                  ),
              ],
            ),
      floatingActionButton: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          FloatingActionButton.small(
            heroTag: 'import',
            tooltip: 'Import playlist code',
            onPressed: () async {
              final code = await _askText(
                context,
                'Import playlist',
                'Paste code',
              );
              if (code == null || code.trim().isEmpty) return;
              final name = await store.importPlaylistCode(code);
              if (!context.mounted) return;
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text(
                    name == null ? 'Invalid playlist code' : 'Imported "$name"',
                  ),
                ),
              );
              _refresh();
            },
            child: const Icon(Icons.download),
          ),
          const SizedBox(height: 12),
          FloatingActionButton.small(
            heroTag: 'importText',
            tooltip: 'Import from pasted list',
            onPressed: () => _importFromText(context),
            child: const Icon(Icons.content_paste),
          ),
          const SizedBox(height: 12),
          FloatingActionButton(
            heroTag: 'new',
            tooltip: 'New playlist',
            onPressed: () async {
              final name = await _askText(context, 'New playlist', 'Name');
              if (name == null || name.trim().isEmpty) return;
              await store.createPlaylist(name.trim());
              _refresh();
            },
            child: const Icon(Icons.add),
          ),
        ],
      ),
    );
  }
}

class PlaylistDetailPage extends StatefulWidget {
  final String name;
  final List<Song> songs;
  const PlaylistDetailPage({
    super.key,
    required this.name,
    required this.songs,
  });

  @override
  State<PlaylistDetailPage> createState() => _PlaylistDetailPageState();
}

class _PlaylistDetailPageState extends State<PlaylistDetailPage> {
  late List<Song> _songs;

  @override
  void initState() {
    super.initState();
    _songs = List.of(widget.songs);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.name),
        actions: [
          IconButton(
            icon: const Icon(Icons.play_arrow),
            tooltip: 'Play all',
            onPressed: _songs.isEmpty
                ? null
                : () => audioHandler.playSongs(_songs, 0),
          ),
        ],
      ),
      body: _songs.isEmpty
          ? const Center(child: Text('This playlist is empty'))
          : ListView.builder(
              itemCount: _songs.length,
              itemBuilder: (context, i) {
                final song = _songs[i];
                return SongTile(
                  songs: _songs,
                  index: i,
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        icon: const Icon(Icons.more_vert),
                        onPressed: () => showSongMenu(context, song),
                      ),
                      IconButton(
                        icon: const Icon(Icons.remove_circle_outline),
                        onPressed: () async {
                          await store.removeFromPlaylist(
                            widget.name,
                            song.id,
                          );
                          setState(() => _songs.removeAt(i));
                        },
                      ),
                    ],
                  ),
                );
              },
            ),
    );
  }
}

/// Downloads, local files, stats and theme.
class LibraryPage extends StatefulWidget {
  const LibraryPage({super.key});

  @override
  State<LibraryPage> createState() => _LibraryPageState();
}

class _LibraryPageState extends State<LibraryPage> {
  List<Song> _downloads = [];
  List<(Song, int)> _top = [];

  static const _accents = <String, int>{
    'Green': 0xFF1ED760,
    'Cyan': 0xFF00E5FF,
    'Violet': 0xFF8B5CF6,
    'Pink': 0xFFFF4D8D,
    'Orange': 0xFFFF8A00,
    'Silver': 0xFFC0C0C0,
  };

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    final downloads = await store.downloads();
    final top = await store.topPlayed();
    if (mounted) {
      setState(() {
        _downloads = downloads;
        _top = top;
      });
    }
  }

  Future<void> _pickLocalFiles() async {
    try {
      final files = await FilePicker.pickFiles(type: FileType.audio);
      final songs = <Song>[];
      for (final file in files) {
        if (file.path == null) continue;
        songs.add(
          Song(
            id: 'local_${file.path.hashCode}',
            title: file.name.replaceAll(RegExp(r'\.[^.]+$'), ''),
            artist: 'On this device',
            album: '',
            image: '',
            durationSeconds: 0,
            encryptedUrl: '',
            localPath: file.path,
          ),
        );
      }
      if (songs.isNotEmpty) {
        await audioHandler.playSongs(songs, 0);
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not open file picker')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return RefreshIndicator(
      onRefresh: _refresh,
      child: ListView(
        padding: const EdgeInsets.only(bottom: 90),
        children: [
          const ListTile(
            title: Text(
              'Downloads (offline)',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
          ),
          if (_downloads.isEmpty)
            const ListTile(
              subtitle: Text(
                'No downloads yet. Use the download button in the player.',
              ),
            ),
          for (var i = 0; i < _downloads.length; i++)
            ListTile(
              leading: const Icon(Icons.download_done),
              title: Text(
                _downloads[i].title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(
                _downloads[i].artist,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: IconButton(
                icon: const Icon(Icons.delete_outline),
                onPressed: () async {
                  final song = _downloads[i];
                  if (song.localPath != null) {
                    try {
                      await File(song.localPath!).delete();
                    } catch (_) {}
                  }
                  await store.removeDownload(song.id);
                  _refresh();
                },
              ),
              onTap: () => audioHandler.playSongs(_downloads, i),
              onLongPress: () => showSongMenu(context, _downloads[i]),
            ),
          const Divider(),
          ListTile(
            leading: const Icon(Icons.folder_open),
            title: const Text('Play local music files'),
            subtitle: const Text('Pick audio files from your phone'),
            onTap: _pickLocalFiles,
          ),
          const Divider(),
          const ListTile(
            title: Text(
              'Your stats - most played',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
          ),
          if (_top.isEmpty)
            const ListTile(subtitle: Text('Play some songs first')),
          for (final (song, count) in _top.take(10))
            ListTile(
              leading: const Icon(Icons.bar_chart),
              title: Text(
                song.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(
                song.artist,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: Text('$count plays'),
              onTap: () => audioHandler.playSongs([song], 0),
            onLongPress: () => showSongMenu(context, song),
            ),
          const Divider(),
          const ListTile(
            title: Text(
              'Backup & restore',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
          ),
          ListTile(
            leading: const Icon(Icons.backup),
            title: const Text('Copy backup (JSON)'),
            subtitle: const Text('Liked, playlists, recent, settings'),
            onTap: () async {
              final backup = await store.exportBackup();
              await Clipboard.setData(ClipboardData(text: backup));
              if (context.mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text('Backup copied. Save it anywhere safe.'),
                  ),
                );
              }
            },
          ),
          ListTile(
            leading: const Icon(Icons.restore),
            title: const Text('Restore backup'),
            subtitle: const Text('Paste a Byte backup JSON'),
            onTap: () async {
              final text = await _askText(
                context,
                'Restore backup',
                'Paste backup JSON',
                multiline: true,
              );
              if (text == null || text.trim().isEmpty) return;
              final summary = await store.importBackup(text);
              if (!context.mounted) return;
              if (summary != null) {
                accentColor.value = Color(await store.accentColor());
                audioHandler.preferredQuality =
                    await store.preferredQuality();
                audioHandler.crossfadeSeconds =
                    await store.crossfadeSeconds();
              }
              if (!context.mounted) return;
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text(summary ?? 'That is not a Byte backup'),
                ),
              );
              _refresh();
            },
          ),
          const Divider(),
          const ListTile(
            title: Text(
              'Theme accent',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Wrap(
              spacing: 10,
              children: [
                for (final entry in _accents.entries)
                  ChoiceChip(
                    label: Text(entry.key),
                    selected: accentColor.value.toARGB32() == entry.value,
                    onSelected: (_) async {
                      accentColor.value = Color(entry.value);
                      await store.setAccentColor(entry.value);
                      setState(() {});
                    },
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
