import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'package:just_audio/just_audio.dart';

import 'api.dart';
import 'audio_handler.dart';
import 'features.dart';
import 'globals.dart';
import 'song.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  audioHandler = await AudioService.init(
    builder: () => ByteAudioHandler(),
    config: const AudioServiceConfig(
      androidNotificationChannelId: 'com.apurba003.byte.audio',
      androidNotificationChannelName: 'Byte playback',
      androidNotificationOngoing: true,
      androidStopForegroundOnPause: true,
    ),
  );
  audioHandler.onSongStarted = (song) {
    store.recordPlay(song);
    store.addRecent(song);
  };
  accentColor.value = Color(await store.accentColor());
  runApp(const ByteApp());
}

class ByteApp extends StatelessWidget {
  const ByteApp({super.key});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<Color>(
      valueListenable: accentColor,
      builder: (context, accent, _) => MaterialApp(
        title: 'Byte',
        debugShowCheckedModeBanner: false,
        theme: ThemeData.dark(useMaterial3: true).copyWith(
          colorScheme: ColorScheme.dark(
            primary: accent,
            surface: const Color(0xFF121212),
          ),
          scaffoldBackgroundColor: const Color(0xFF0A0A0A),
        ),
        home: const HomePage(),
      ),
    );
  }
}

String fmtDuration(Duration d) {
  final m = d.inMinutes;
  final s = d.inSeconds % 60;
  return '$m:${s.toString().padLeft(2, '0')}';
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final _searchController = TextEditingController();
  List<Song> _results = [];
  List<Song> _liked = [];
  List<Song> _recent = [];
  bool _loading = true;
  String? _error;
  int _tab = 0;
  StreamSubscription<String>? _msgSub;

  @override
  void initState() {
    super.initState();
    _loadHome();
    _msgSub = audioHandler.messages.listen((msg) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
    });
  }

  @override
  void dispose() {
    _msgSub?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _loadHome() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final songs = await SaavnApi.search('top hindi hits 2026');
      final liked = await store.liked();
      final recent = await store.recent();
      if (!mounted) return;
      setState(() {
        _results = songs;
        _liked = liked;
        _recent = recent;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = 'Could not load songs. Check your internet and retry.';
      });
    }
  }

  Future<void> _search(String query) async {
    if (query.trim().isEmpty) return;
    setState(() {
      _loading = true;
      _error = null;
      _tab = 0;
    });
    try {
      final songs = await SaavnApi.search(query.trim());
      if (!mounted) return;
      setState(() {
        _results = songs;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = 'Search failed. Check your internet and retry.';
      });
    }
  }

  Future<void> _play(List<Song> songs, int index) async {
    await store.addRecent(songs[index]);
    await audioHandler.playSongs(songs, index);
    final recent = await store.recent();
    if (mounted) setState(() => _recent = recent);
  }

  Widget _songTile(List<Song> songs, int index) {
    final song = songs[index];
    return StreamBuilder<MediaItem?>(
      stream: audioHandler.mediaItem,
      builder: (context, snapshot) {
        final isCurrent = snapshot.data?.id == song.id;
        return ListTile(
          leading: ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: song.image.isEmpty
                ? Container(
                    width: 52,
                    height: 52,
                    color: Colors.white12,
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
                      color: Colors.white12,
                      child: const Icon(Icons.music_note),
                    ),
                  ),
          ),
          title: Text(
            song.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: isCurrent ? const Color(0xFF1ED760) : null,
              fontWeight: isCurrent ? FontWeight.bold : null,
            ),
          ),
          subtitle: Text(
            song.artist,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          trailing: Text(fmtDuration(Duration(seconds: song.durationSeconds))),
          onTap: () => _play(songs, index),
          onLongPress: () => showSongMenu(context, song),
        );
      },
    );
  }

  Widget _songList(List<Song> songs, String emptyText) {
    if (songs.isEmpty) {
      return Center(child: Text(emptyText));
    }
    return ListView.builder(
      padding: const EdgeInsets.only(bottom: 90),
      itemCount: songs.length,
      itemBuilder: (context, i) => _songTile(songs, i),
    );
  }

  @override
  Widget build(BuildContext context) {
    final pages = [
      _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
          ? Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(_error!),
                  const SizedBox(height: 12),
                  ElevatedButton(
                    onPressed: _loadHome,
                    child: const Text('Retry'),
                  ),
                ],
              ),
            )
          : _songList(_results, 'No songs found'),
      _songList(_liked, 'No liked songs yet. Tap the heart in the player.'),
      _songList(_recent, 'Nothing played yet'),
      const PlaylistsPage(),
      const LibraryPage(),
    ];
    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'Byte',
          style: TextStyle(fontWeight: FontWeight.bold, fontSize: 26),
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.graphic_eq),
            tooltip: 'AudioLab',
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const AudioLabPage()),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.info_outline),
            tooltip: 'About',
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const AboutPage()),
            ),
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(12),
            child: TextField(
              controller: _searchController,
              textInputAction: TextInputAction.search,
              onSubmitted: _search,
              decoration: InputDecoration(
                hintText: 'Search songs, artists...',
                prefixIcon: const Icon(Icons.search),
                filled: true,
                fillColor: Colors.white10,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(28),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
          ),
          Expanded(child: pages[_tab]),
        ],
      ),
      bottomNavigationBar: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const MiniPlayer(),
          NavigationBar(
            selectedIndex: _tab,
            onDestinationSelected: (i) async {
              if (i == 1) _liked = await store.liked();
              if (i == 2) _recent = await store.recent();
              setState(() => _tab = i);
            },
            destinations: const [
              NavigationDestination(icon: Icon(Icons.home), label: 'Home'),
              NavigationDestination(icon: Icon(Icons.favorite), label: 'Liked'),
              NavigationDestination(icon: Icon(Icons.history), label: 'Recent'),
              NavigationDestination(
                icon: Icon(Icons.queue_music),
                label: 'Playlists',
              ),
              NavigationDestination(
                icon: Icon(Icons.library_music),
                label: 'Library',
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class MiniPlayer extends StatelessWidget {
  const MiniPlayer({super.key});

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<MediaItem?>(
      stream: audioHandler.mediaItem,
      builder: (context, snapshot) {
        final item = snapshot.data;
        if (item == null) return const SizedBox.shrink();
        return Material(
          color: const Color(0xFF1C1C1C),
          child: ListTile(
            leading: item.artUri == null
                ? const Icon(Icons.music_note)
                : ClipRRect(
                    borderRadius: BorderRadius.circular(6),
                    child: Image.network(
                      item.artUri.toString(),
                      width: 44,
                      height: 44,
                      fit: BoxFit.cover,
                    ),
                  ),
            title: Text(
              item.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            subtitle: Text(
              item.artist ?? '',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            trailing: StreamBuilder<PlaybackState>(
              stream: audioHandler.playbackState,
              builder: (context, stateSnap) {
                final playing = stateSnap.data?.playing ?? false;
                final buffering =
                    stateSnap.data?.processingState ==
                        AudioProcessingState.buffering ||
                    stateSnap.data?.processingState ==
                        AudioProcessingState.loading;
                if (buffering) {
                  return const SizedBox(
                    width: 24,
                    height: 24,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  );
                }
                return IconButton(
                  icon: Icon(playing ? Icons.pause : Icons.play_arrow),
                  onPressed: () =>
                      playing ? audioHandler.pause() : audioHandler.play(),
                );
              },
            ),
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const PlayerPage()),
            ),
          ),
        );
      },
    );
  }
}

class PlayerPage extends StatefulWidget {
  const PlayerPage({super.key});

  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<PlayerPage> {
  bool _liked = false;
  String? _likedForId;

  Future<void> _refreshLiked(String id) async {
    final liked = await store.isLiked(id);
    if (mounted) {
      setState(() {
        _liked = liked;
        _likedForId = id;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Now Playing'),
        actions: [
          IconButton(
            icon: const Icon(Icons.graphic_eq),
            tooltip: 'AudioLab',
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const AudioLabPage()),
            ),
          ),
        ],
      ),
      body: StreamBuilder<MediaItem?>(
        stream: audioHandler.mediaItem,
        builder: (context, snapshot) {
          final item = snapshot.data;
          final song = audioHandler.currentSong;
          if (item == null || song == null) {
            return const Center(child: Text('Nothing playing'));
          }
          if (_likedForId != song.id) {
            WidgetsBinding.instance.addPostFrameCallback(
              (_) => _refreshLiked(song.id),
            );
          }
          return Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              children: [
                const Spacer(),
                ClipRRect(
                  borderRadius: BorderRadius.circular(16),
                  child: song.image.isEmpty
                      ? Container(
                          width: 280,
                          height: 280,
                          color: Colors.white12,
                          child: const Icon(Icons.music_note, size: 90),
                        )
                      : Image.network(
                          song.image,
                          width: 280,
                          height: 280,
                          fit: BoxFit.cover,
                        ),
                ),
                const SizedBox(height: 24),
                Text(
                  song.title,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontSize: 22,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  song.artist,
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white70),
                ),
                const SizedBox(height: 20),
                StreamBuilder<Duration>(
                  stream: audioHandler.player.positionStream,
                  builder: (context, posSnap) {
                    final position = posSnap.data ?? Duration.zero;
                    final total =
                        audioHandler.player.duration ??
                        Duration(seconds: song.durationSeconds);
                    final maxMs = total.inMilliseconds.toDouble();
                    final value = position.inMilliseconds
                        .clamp(0, maxMs.toInt())
                        .toDouble();
                    return Column(
                      children: [
                        Slider(
                          min: 0,
                          max: maxMs <= 0 ? 1 : maxMs,
                          value: maxMs <= 0 ? 0 : value,
                          onChanged: (v) => audioHandler.seek(
                            Duration(milliseconds: v.toInt()),
                          ),
                        ),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Text(fmtDuration(position)),
                            Text(fmtDuration(total)),
                          ],
                        ),
                      ],
                    );
                  },
                ),
                const SizedBox(height: 12),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: [
                    IconButton(
                      icon: Icon(
                        Icons.shuffle,
                        color: audioHandler.shuffleEnabled
                            ? const Color(0xFF1ED760)
                            : null,
                      ),
                      onPressed: () async {
                        await audioHandler.setShuffleMode(
                          audioHandler.shuffleEnabled
                              ? AudioServiceShuffleMode.none
                              : AudioServiceShuffleMode.all,
                        );
                        setState(() {});
                      },
                    ),
                    IconButton(
                      iconSize: 40,
                      icon: const Icon(Icons.skip_previous),
                      onPressed: audioHandler.skipToPrevious,
                    ),
                    StreamBuilder<PlayerState>(
                      stream: audioHandler.player.playerStateStream,
                      builder: (context, stateSnap) {
                        final playing = stateSnap.data?.playing ?? false;
                        final processing = stateSnap.data?.processingState;
                        final buffering =
                            processing == ProcessingState.buffering ||
                            processing == ProcessingState.loading;
                        return IconButton(
                          iconSize: 72,
                          icon: buffering
                              ? const CircularProgressIndicator()
                              : Icon(
                                  playing
                                      ? Icons.pause_circle_filled
                                      : Icons.play_circle_filled,
                                ),
                          onPressed: () => playing
                              ? audioHandler.pause()
                              : audioHandler.play(),
                        );
                      },
                    ),
                    IconButton(
                      iconSize: 40,
                      icon: const Icon(Icons.skip_next),
                      onPressed: () => audioHandler.skipToNext(),
                    ),
                    IconButton(
                      icon: Icon(
                        audioHandler.repeatModeValue ==
                                AudioServiceRepeatMode.one
                            ? Icons.repeat_one
                            : Icons.repeat,
                        color:
                            audioHandler.repeatModeValue !=
                                AudioServiceRepeatMode.none
                            ? const Color(0xFF1ED760)
                            : null,
                      ),
                      onPressed: () async {
                        final next = switch (audioHandler.repeatModeValue) {
                          AudioServiceRepeatMode.none =>
                            AudioServiceRepeatMode.all,
                          AudioServiceRepeatMode.all =>
                            AudioServiceRepeatMode.one,
                          _ => AudioServiceRepeatMode.none,
                        };
                        await audioHandler.setRepeatMode(next);
                        setState(() {});
                      },
                    ),
                  ],
                ),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    IconButton(
                      icon: Icon(
                        _liked ? Icons.favorite : Icons.favorite_border,
                        color: _liked ? Colors.redAccent : null,
                      ),
                      onPressed: () async {
                        final nowLiked = await store.toggleLike(song);
                        if (mounted) setState(() => _liked = nowLiked);
                      },
                    ),
                    IconButton(
                      icon: const Icon(Icons.lyrics),
                      tooltip: 'Lyrics',
                      onPressed: () => Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) => LyricsPage(song: song),
                        ),
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.download),
                      tooltip: 'Download for offline',
                      onPressed: () => downloadSong(context, song),
                    ),
                    IconButton(
                      icon: const Icon(Icons.playlist_add),
                      tooltip: 'Add to playlist',
                      onPressed: () => showAddToPlaylist(context, song),
                    ),
                  ],
                ),
                const Spacer(),
              ],
            ),
          );
        },
      ),
    );
  }
}

/// AudioLab: equalizer presets, bass boost, playback speed, sleep timer.
/// Everything is applied to the live audio pipeline; on devices without
/// audio effects the controls simply do nothing instead of crashing.
class AudioLabPage extends StatefulWidget {
  const AudioLabPage({super.key});

  @override
  State<AudioLabPage> createState() => _AudioLabPageState();
}

class _AudioLabPageState extends State<AudioLabPage> {
  static const _presets = <String, List<double>>{
    'Flat': [0, 0, 0, 0, 0],
    'Bass Boost': [7, 5, 2, 0, 0],
    'Vocal': [-2, 1, 5, 4, 1],
    'Treble': [0, 0, 2, 5, 7],
    'Rock': [5, 3, -1, 3, 5],
    'Pop': [-1, 2, 4, 2, -1],
    'Jazz': [4, 2, -1, 2, 4],
    'Classical': [3, 1, -1, 1, 3],
  };

  String _selectedPreset = 'Flat';
  double _bass = 0;
  double _treble = 0;
  double _speed = 1.0;
  int? _sleepMinutes;

  Future<void> _applyPreset(String name) async {
    setState(() => _selectedPreset = name);
    await audioHandler.applyEqualizerPreset(_presets[name]!);
  }

  Future<void> _applyBassTreble() async {
    // Bass slider drives the loudness enhancer + low bands,
    // treble slider drives the high bands.
    await audioHandler.setBassBoost(_bass > 0 ? _bass : 0);
    await audioHandler.applyEqualizerPreset([
      _bass,
      _bass * 0.6,
      0,
      _treble * 0.6,
      _treble,
    ]);
    if (mounted) setState(() => _selectedPreset = 'Custom');
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('AudioLab')),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          const Text(
            'Equalizer presets',
            style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              for (final name in _presets.keys)
                ChoiceChip(
                  label: Text(name),
                  selected: _selectedPreset == name,
                  onSelected: (_) => _applyPreset(name),
                ),
            ],
          ),
          const SizedBox(height: 28),
          Text(
            'Bass  ${_bass.toStringAsFixed(0)} dB',
            style: const TextStyle(fontSize: 16),
          ),
          Slider(
            min: -6,
            max: 10,
            divisions: 16,
            value: _bass,
            onChanged: (v) => setState(() => _bass = v),
            onChangeEnd: (_) => _applyBassTreble(),
          ),
          Text(
            'Treble  ${_treble.toStringAsFixed(0)} dB',
            style: const TextStyle(fontSize: 16),
          ),
          Slider(
            min: -6,
            max: 10,
            divisions: 16,
            value: _treble,
            onChanged: (v) => setState(() => _treble = v),
            onChangeEnd: (_) => _applyBassTreble(),
          ),
          const SizedBox(height: 20),
          Text(
            'Playback speed  ${_speed.toStringAsFixed(2)}x',
            style: const TextStyle(fontSize: 16),
          ),
          Slider(
            min: 0.5,
            max: 2.0,
            divisions: 30,
            value: _speed,
            onChanged: (v) {
              setState(() => _speed = v);
              audioHandler.setSpeed(v);
            },
          ),
          const SizedBox(height: 20),
          const Text(
            'Sleep timer',
            style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              ChoiceChip(
                label: const Text('Off'),
                selected: _sleepMinutes == null,
                onSelected: (_) {
                  setState(() => _sleepMinutes = null);
                  audioHandler.setSleepTimer(null);
                },
              ),
              for (final minutes in [5, 10, 15, 30, 45, 60])
                ChoiceChip(
                  label: Text('$minutes min'),
                  selected: _sleepMinutes == minutes,
                  onSelected: (_) {
                    setState(() => _sleepMinutes = minutes);
                    audioHandler.setSleepTimer(Duration(minutes: minutes));
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text('Sleep timer set for $minutes minutes'),
                      ),
                    );
                  },
                ),
            ],
          ),
          const SizedBox(height: 28),
          const Text(
            'Note: Equalizer aur bass boost phone ke audio effects par '
            'depend karte hain. Kuch phones par yeh kaam nahi karte — '
            'wahan app crash nahi hoga, bas effect nahi lagega.',
            style: TextStyle(color: Colors.white60),
          ),
        ],
      ),
    );
  }
}

class AboutPage extends StatelessWidget {
  const AboutPage({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('About Byte')),
      body: const Padding(
        padding: EdgeInsets.all(24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Byte',
              style: TextStyle(fontSize: 36, fontWeight: FontWeight.bold),
            ),
            SizedBox(height: 8),
            Text('Version 1.0.0'),
            SizedBox(height: 24),
            Text(
              'Created and owned by Apurba Laskar (@Apurba003 on GitHub).',
              style: TextStyle(fontSize: 17),
            ),
            SizedBox(height: 16),
            Text(
              'Byte is a simple, reliable music player with search, '
              'background playback, liked songs, recently played and '
              'AudioLab (equalizer presets, bass/treble, playback speed '
              'and sleep timer). If a stream stalls, Byte automatically '
              'resumes from the same position instead of restarting '
              'the song.',
              style: TextStyle(color: Colors.white70, height: 1.5),
            ),
          ],
        ),
      ),
    );
  }
}
