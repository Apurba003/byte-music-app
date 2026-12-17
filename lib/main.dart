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
  audioHandler.preferredQuality = await store.preferredQuality();
  audioHandler.crossfadeSeconds = await store.crossfadeSeconds();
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
            secondary: const Color(0xFFFF4563),
            surface: const Color(0xFF1B191A),
          ),
          scaffoldBackgroundColor: Colors.black,
          appBarTheme: const AppBarTheme(
            backgroundColor: Colors.black,
            surfaceTintColor: Colors.transparent,
            titleTextStyle: TextStyle(
              fontSize: 20,
              fontWeight: FontWeight.w800,
              letterSpacing: -0.4,
              color: Colors.white,
            ),
          ),
          navigationBarTheme: const NavigationBarThemeData(
            backgroundColor: Color(0xFF1B191A),
            indicatorColor: Color(0x33FF4563),
          ),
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
  List<HomeSection> _sections = [];
  List<Song> _results = [];
  List<BrowseItem> _albumResults = [];
  List<BrowseItem> _artistResults = [];
  List<BrowseItem> _playlistResults = [];
  String _query = '';
  int _searchTab = 0; // 0 songs, 1 albums, 2 artists, 3 playlists
  List<Song> _liked = [];
  List<Song> _recent = [];
  bool _loading = true;
  bool _searching = false;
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
      final sections = await SaavnApi.homeSections();
      final liked = await store.liked();
      final recent = await store.recent();
      if (!mounted) return;
      setState(() {
        _sections = sections;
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
      _searching = true;
      _query = query.trim();
      _error = null;
      _tab = 0;
      _searchTab = 0;
    });
    try {
      final results = await Future.wait([
        SaavnApi.search(_query),
        SaavnApi.searchAlbums(_query).catchError((_) => <BrowseItem>[]),
        SaavnApi.searchArtists(_query).catchError((_) => <BrowseItem>[]),
        SaavnApi.searchPlaylists(_query).catchError((_) => <BrowseItem>[]),
      ]);
      if (!mounted) return;
      if ((results[0] as List).isEmpty &&
          (results[1] as List).isEmpty &&
          (results[2] as List).isEmpty &&
          (results[3] as List).isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('No results for "$_query". Try another search.')),
        );
      }
      setState(() {
        _results = results[0] as List<Song>;
        _albumResults = results[1] as List<BrowseItem>;
        _artistResults = results[2] as List<BrowseItem>;
        _playlistResults = results[3] as List<BrowseItem>;
        _searching = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _searching = false;
        _error = 'Search failed. Check your internet and retry.';
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Search failed. Check your internet and retry.'),
        ),
      );
    }
  }

  void _clearSearch() {
    setState(() {
      _query = '';
      _results = [];
      _albumResults = [];
      _artistResults = [];
      _playlistResults = [];
      _error = null;
    });
    _searchController.clear();
  }

  Widget _songTile(List<Song> songs, int index) =>
      SongTile(songs: songs, index: index);

  Widget _homeBody() {
    if (_loading) return const Center(child: CircularProgressIndicator());
    if (_error != null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(_error!),
            const SizedBox(height: 12),
            ElevatedButton(onPressed: _loadHome, child: const Text('Retry')),
          ],
        ),
      );
    }
    if (_query.isNotEmpty) return _searchBody();
    return RefreshIndicator(
      onRefresh: _loadHome,
      child: ListView(
        padding: const EdgeInsets.only(bottom: 110),
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: Text(
              'Home',
              style: TextStyle(
                fontSize: 34,
                fontWeight: FontWeight.w800,
                letterSpacing: -0.9,
              ),
            ),
          ),
          for (final section in _sections) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 20, 16, 10),
              child: Text(
                section.title,
                style: const TextStyle(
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
                padding: const EdgeInsets.symmetric(horizontal: 16),
                itemCount: section.items.length,
                itemBuilder: (context, i) =>
                    BrowseCard(item: section.items[i]),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _searchBody() {
    if (_searching) return const Center(child: CircularProgressIndicator());
    final tabs = ['Songs', 'Albums', 'Artists', 'Playlists'];
    Widget body;
    switch (_searchTab) {
      case 1:
        body = _browseList(_albumResults, 'No albums found');
      case 2:
        body = _browseList(_artistResults, 'No artists found');
      case 3:
        body = _browseList(_playlistResults, 'No playlists found');
      default:
        body = _songList(_results, 'No songs found');
    }
    return Column(
      children: [
        SizedBox(
          height: 48,
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            children: [
              for (var i = 0; i < tabs.length; i++)
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: ChoiceChip(
                    label: Text(tabs[i]),
                    selected: _searchTab == i,
                    onSelected: (_) => setState(() => _searchTab = i),
                  ),
                ),
            ],
          ),
        ),
        Expanded(child: body),
      ],
    );
  }

  Widget _browseList(List<BrowseItem> items, String emptyText) {
    if (items.isEmpty) return Center(child: Text(emptyText));
    return ListView.builder(
      padding: const EdgeInsets.only(bottom: 110),
      itemCount: items.length,
      itemBuilder: (context, i) {
        final item = items[i];
        return ListTile(
          leading: ClipRRect(
            borderRadius: BorderRadius.circular(
              item.type == 'artist' ? 26 : 8,
            ),
            child: item.image.isEmpty
                ? Container(
                    width: 52,
                    height: 52,
                    color: const Color(0xFF252224),
                    child: const Icon(Icons.music_note),
                  )
                : Image.network(
                    item.image,
                    width: 52,
                    height: 52,
                    fit: BoxFit.cover,
                  ),
          ),
          title: Text(item.title, maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle: Text(
            item.subtitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => Navigator.push(
            context,
            MaterialPageRoute(
              builder: (_) => item.type == 'artist'
                  ? ArtistPage(item: item)
                  : CollectionPage(item: item),
            ),
          ),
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
      _homeBody(),
      _songList(_liked, 'No liked songs yet. Tap the heart in the player.'),
      _songList(_recent, 'Nothing played yet'),
      const PlaylistsPage(),
      const LibraryPage(),
    ];
    return Scaffold(
      appBar: AppBar(
        title: RichText(
          text: const TextSpan(
            children: [
              TextSpan(
                text: 'b) ',
                style: TextStyle(
                  fontWeight: FontWeight.w800,
                  fontSize: 26,
                  color: Color(0xFFFF4563),
                ),
              ),
              TextSpan(
                text: 'Byte',
                style: TextStyle(
                  fontWeight: FontWeight.w800,
                  fontSize: 24,
                  letterSpacing: -0.5,
                  color: Colors.white,
                ),
              ),
            ],
          ),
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
                hintText: 'Search songs, albums, artists, playlists...',
                prefixIcon: const Icon(Icons.search),
                suffixIcon: _query.isEmpty
                    ? null
                    : IconButton(
                        icon: const Icon(Icons.close),
                        onPressed: _clearSearch,
                      ),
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
        return Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
          child: Material(
            color: const Color(0xE61C1C1E),
            elevation: 8,
            borderRadius: BorderRadius.circular(18),
            child: InkWell(
              borderRadius: BorderRadius.circular(18),
              onTap: () => Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => const PlayerPage()),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ListTile(
                    dense: true,
                    leading: item.artUri == null
                        ? const Icon(Icons.music_note)
                        : ClipRRect(
                            borderRadius: BorderRadius.circular(8),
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
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                    subtitle: Text(
                      item.artist ?? '',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: Color(0xFF98989F)),
                    ),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          icon: const Icon(Icons.queue_music),
                          tooltip: 'Queue',
                          onPressed: () => Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (_) => const QueuePage(),
                            ),
                          ),
                        ),
                        StreamBuilder<PlaybackState>(
                          stream: audioHandler.playbackState,
                          builder: (context, stateSnap) {
                            final playing =
                                stateSnap.data?.playing ?? false;
                            final buffering =
                                stateSnap.data?.processingState ==
                                    AudioProcessingState.buffering ||
                                stateSnap.data?.processingState ==
                                    AudioProcessingState.loading;
                            if (buffering) {
                              return const SizedBox(
                                width: 24,
                                height: 24,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              );
                            }
                            return IconButton(
                              icon: Icon(
                                playing ? Icons.pause : Icons.play_arrow,
                              ),
                              onPressed: () => playing
                                  ? audioHandler.pause()
                                  : audioHandler.play(),
                            );
                          },
                        ),
                        IconButton(
                          icon: const Icon(Icons.skip_next),
                          onPressed: () => audioHandler.skipToNext(),
                        ),
                      ],
                    ),
                  ),
                  StreamBuilder<Duration>(
                    stream: audioHandler.player.positionStream,
                    builder: (context, posSnap) {
                      final total =
                          audioHandler.player.duration?.inMilliseconds ?? 0;
                      final pos = posSnap.data?.inMilliseconds ?? 0;
                      return ClipRRect(
                        borderRadius: const BorderRadius.vertical(
                          bottom: Radius.circular(18),
                        ),
                        child: LinearProgressIndicator(
                          value: total <= 0
                              ? null
                              : (pos / total).clamp(0.0, 1.0),
                          minHeight: 2,
                          backgroundColor: Colors.white12,
                          color: const Color(0xFFFF4563),
                        ),
                      );
                    },
                  ),
                ],
              ),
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
                            ? const Color(0xFFFF5C78)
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
                            ? const Color(0xFFFF5C78)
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
                    IconButton(
                      icon: const Icon(Icons.queue_music),
                      tooltip: 'Queue',
                      onPressed: () => Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) => const QueuePage(),
                        ),
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.more_vert),
                      tooltip: 'More',
                      onPressed: () => showSongMenu(context, song),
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
  bool _sleepAtEnd = false;
  late double _crossfade = audioHandler.crossfadeSeconds;
  late int _quality = audioHandler.preferredQuality;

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
                selected: _sleepMinutes == null && !_sleepAtEnd,
                onSelected: (_) {
                  setState(() {
                    _sleepMinutes = null;
                    _sleepAtEnd = false;
                  });
                  audioHandler.setSleepTimer(null);
                },
              ),
              ChoiceChip(
                label: const Text('End of song'),
                selected: _sleepAtEnd,
                onSelected: (_) {
                  setState(() {
                    _sleepAtEnd = true;
                    _sleepMinutes = null;
                  });
                  audioHandler.setSleepAtSongEnd(true);
                },
              ),
              for (final minutes in [5, 10, 15, 30, 45, 60])
                ChoiceChip(
                  label: Text('$minutes min'),
                  selected: _sleepMinutes == minutes,
                  onSelected: (_) {
                    setState(() {
                      _sleepMinutes = minutes;
                      _sleepAtEnd = false;
                    });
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
          Text(
            'Crossfade  ${_crossfade.toStringAsFixed(0)}s',
            style: const TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.bold,
            ),
          ),
          Slider(
            min: 0,
            max: 12,
            divisions: 12,
            value: _crossfade,
            onChanged: (v) => setState(() => _crossfade = v),
            onChangeEnd: (v) async {
              audioHandler.crossfadeSeconds = v;
              await store.setCrossfadeSeconds(v);
            },
          ),
          const Text(
            'Gaana badalte time awaaz dhire dhire kam aur zyada hogi.',
            style: TextStyle(color: Colors.white60),
          ),
          const SizedBox(height: 28),
          const Text(
            'Streaming quality',
            style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              for (final (label, value) in [
                ('Auto', 0),
                ('320 kbps', 320),
                ('160 kbps', 160),
                ('96 kbps', 96),
              ])
                ChoiceChip(
                  label: Text(label),
                  selected: _quality == value,
                  onSelected: (_) async {
                    setState(() => _quality = value);
                    audioHandler.preferredQuality = value;
                    await store.setPreferredQuality(value);
                  },
                ),
            ],
          ),
          const SizedBox(height: 8),
          const Text(
            'Auto mein sabse achhi quality se shuru hota hai, network '
            'kamzor ho toh apne aap kam quality par resume hota hai.',
            style: TextStyle(color: Colors.white60),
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
