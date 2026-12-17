import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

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
  await showModalBottomSheet<void>(
    context: context,
    builder: (sheetContext) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(title: Text(song.title), subtitle: Text(song.artist)),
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

Future<String?> _askText(
  BuildContext context,
  String title,
  String hint,
) async {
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
                return ListTile(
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
                  trailing: IconButton(
                    icon: const Icon(Icons.remove_circle_outline),
                    onPressed: () async {
                      await store.removeFromPlaylist(widget.name, song.id);
                      setState(() => _songs.removeAt(i));
                    },
                  ),
                  onTap: () => audioHandler.playSongs(_songs, i),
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
      final result = await FilePicker.platform.pickFiles(
        type: FileType.audio,
        allowMultiple: true,
      );
      if (result == null) return;
      final songs = <Song>[];
      for (final file in result.files) {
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
