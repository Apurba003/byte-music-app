import 'dart:async';
import 'dart:math';

import 'package:audio_service/audio_service.dart';
import 'package:just_audio/just_audio.dart';

import 'song.dart';

/// Audio handler with the playback bug-fix built in.
///
/// The old Byte app restarted a song from the beginning whenever the stream
/// stalled or the URL expired, and some songs never played at all. Here:
///  * on any playback error or long stall, we fetch a FRESH stream URL,
///    drop to a lower quality, and RESUME from the last position;
///  * after all qualities fail, we skip to the next song with a message
///    instead of hanging forever.
class ByteAudioHandler extends BaseAudioHandler with QueueHandler, SeekHandler {
  ByteAudioHandler() {
    _player.playbackEventStream.listen(
      (_) => _broadcastState(),
      onError: (Object e, StackTrace st) => _handlePlaybackError(e),
    );
    _player.processingStateStream.listen((state) {
      _broadcastState();
      if (state == ProcessingState.completed) {
        _onCompleted();
      }
    });
    _player.positionStream.listen((pos) {
      if (pos > _lastKnownPosition) _lastKnownPosition = pos;
    });
    // Stall watchdog: if we are "playing" but stuck buffering at the same
    // position for too long, recover instead of hanging.
    _watchdog = Timer.periodic(const Duration(seconds: 4), (_) {
      final stuck =
          _player.playing &&
          _player.processingState == ProcessingState.buffering &&
          _player.position == _watchdogPosition;
      _watchdogPosition = _player.position;
      if (stuck) {
        _stuckTicks++;
        if (_stuckTicks >= 4) {
          // ~16 seconds stuck
          _stuckTicks = 0;
          _handlePlaybackError('Stream stalled');
        }
      } else {
        _stuckTicks = 0;
      }
    });
  }

  // AudioLab effects, attached to the pipeline so they really apply.
  final AndroidEqualizer equalizer = AndroidEqualizer();
  final AndroidLoudnessEnhancer loudnessEnhancer = AndroidLoudnessEnhancer();

  late final AudioPlayer _player = AudioPlayer(
    audioPipeline: AudioPipeline(
      androidAudioEffects: [equalizer, loudnessEnhancer],
    ),
  );

  AudioPlayer get player => _player;

  final _messageController = StreamController<String>.broadcast();
  Stream<String> get messages => _messageController.stream;

  List<Song> _songs = [];
  int _index = -1;
  int _attempt = 0; // 0 = 320kbps, 1 = 160kbps, 2 = 96kbps
  static const _qualities = [320, 160, 96];
  bool _recovering = false;
  bool _shuffle = false;
  AudioServiceRepeatMode _repeatMode = AudioServiceRepeatMode.none;
  Duration _lastKnownPosition = Duration.zero;
  Duration _watchdogPosition = Duration.zero;
  int _stuckTicks = 0;
  Timer? _watchdog;
  Timer? _sleepTimer;
  final _random = Random();

  /// Called whenever a song actually starts (for stats/recent).
  void Function(Song song)? onSongStarted;
  int _loadGeneration = 0;

  Song? get currentSong =>
      (_index >= 0 && _index < _songs.length) ? _songs[_index] : null;
  int get currentIndex => _index;
  bool get shuffleEnabled => _shuffle;
  AudioServiceRepeatMode get repeatModeValue => _repeatMode;

  MediaItem _toMediaItem(Song song) => MediaItem(
    id: song.id,
    title: song.title,
    artist: song.artist,
    album: song.album,
    duration: Duration(seconds: song.durationSeconds),
    artUri: song.image.isEmpty ? null : Uri.tryParse(song.image),
  );

  /// Start playing [songs] from [startIndex].
  Future<void> playSongs(List<Song> songs, int startIndex) async {
    _songs = List.of(songs);
    queue.add(_songs.map(_toMediaItem).toList());
    await _loadAndPlay(startIndex, Duration.zero, attempt: 0);
  }

  Future<void> _loadAndPlay(
    int index,
    Duration startAt, {
    required int attempt,
  }) async {
    if (index < 0 || index >= _songs.length) return;
    _index = index;
    _attempt = attempt;
    _lastKnownPosition = startAt;
    final generation = ++_loadGeneration;
    final song = _songs[index];
    final item = _toMediaItem(song);
    mediaItem.add(item);
    try {
      final AudioSource source;
      if (song.localPath != null && song.localPath!.isNotEmpty) {
        source = AudioSource.file(song.localPath!, tag: item);
      } else {
        final url = song.streamUrl(_qualities[attempt]);
        if (url.isEmpty) {
          _handlePlaybackError('No stream URL');
          return;
        }
        source = AudioSource.uri(Uri.parse(url), tag: item);
      }
      await _player.setAudioSource(source, initialPosition: startAt);
      if (generation != _loadGeneration) return; // rapid tap: newer load wins
      await _player.play();
      if (startAt == Duration.zero) onSongStarted?.call(song);
    } catch (e) {
      if (generation == _loadGeneration) _handlePlaybackError(e);
    }
    _broadcastState();
  }

  /// THE FIX: never restart from zero. Retry with a fresh URL at a lower
  /// quality, resuming from the last known position. Only give up (and
  /// skip) after every quality has failed.
  Future<void> _handlePlaybackError(Object error) async {
    if (_recovering || currentSong == null) return;
    _recovering = true;
    try {
      final resumeAt = _player.position > Duration.zero
          ? _player.position
          : _lastKnownPosition;
      if (_attempt < _qualities.length - 1) {
        _messageController.add(
          'Connection issue - resuming at lower quality from where it stopped',
        );
        await Future<void>.delayed(const Duration(milliseconds: 600));
        await _loadAndPlay(_index, resumeAt, attempt: _attempt + 1);
      } else {
        _messageController.add(
          'Could not play "${currentSong!.title}" - skipping',
        );
        if (_index + 1 < _songs.length) {
          await _loadAndPlay(_index + 1, Duration.zero, attempt: 0);
        } else {
          await _player.stop();
          _broadcastState();
        }
      }
    } finally {
      _recovering = false;
    }
  }

  Future<void> _onCompleted() async {
    if (_repeatMode == AudioServiceRepeatMode.one) {
      await _loadAndPlay(_index, Duration.zero, attempt: 0);
      return;
    }
    await skipToNext(fromCompletion: true);
  }

  @override
  Future<void> play() => _player.play();

  @override
  Future<void> pause() => _player.pause();

  @override
  Future<void> stop() async {
    _sleepTimer?.cancel();
    await _player.stop();
    await super.stop();
  }

  @override
  Future<void> seek(Duration position) async {
    final total = _player.duration;
    var target = position < Duration.zero ? Duration.zero : position;
    if (total != null && target > total) target = total;
    _lastKnownPosition = target;
    await _player.seek(target);
  }

  @override
  Future<void> skipToNext({bool fromCompletion = false}) async {
    if (_songs.isEmpty) return;
    int next;
    if (_shuffle && _songs.length > 1) {
      do {
        next = _random.nextInt(_songs.length);
      } while (next == _index);
    } else {
      next = _index + 1;
    }
    if (next >= _songs.length) {
      if (_repeatMode == AudioServiceRepeatMode.all || !fromCompletion) {
        next = 0;
      } else {
        await _player.pause();
        await _player.seek(Duration.zero);
        _broadcastState();
        return;
      }
    }
    await _loadAndPlay(next, Duration.zero, attempt: 0);
  }

  @override
  Future<void> skipToPrevious() async {
    if (_player.position > const Duration(seconds: 4)) {
      await seek(Duration.zero);
      return;
    }
    final prev = _index - 1 < 0 ? _songs.length - 1 : _index - 1;
    await _loadAndPlay(prev, Duration.zero, attempt: 0);
  }

  @override
  Future<void> setShuffleMode(AudioServiceShuffleMode shuffleMode) async {
    _shuffle = shuffleMode != AudioServiceShuffleMode.none;
    _broadcastState();
  }

  @override
  Future<void> setRepeatMode(AudioServiceRepeatMode repeatMode) async {
    _repeatMode = repeatMode;
    _broadcastState();
  }

  // ---- AudioLab -------------------------------------------------------

  /// Apply an equalizer preset. [gainsDb] are target gains for
  /// low -> high frequencies; they are mapped onto however many bands
  /// the device actually has. Safe on devices without effects.
  Future<void> applyEqualizerPreset(List<double> gainsDb) async {
    try {
      final params = await equalizer.parameters;
      final bands = params.bands;
      if (bands.isEmpty) return;
      await equalizer.setEnabled(true);
      for (var i = 0; i < bands.length; i++) {
        final t = bands.length == 1 ? 0.0 : i / (bands.length - 1);
        final pos = t * (gainsDb.length - 1);
        final lo = pos.floor();
        final hi = min(lo + 1, gainsDb.length - 1);
        final gain = gainsDb[lo] + (gainsDb[hi] - gainsDb[lo]) * (pos - lo);
        final clamped = gain.clamp(
          params.minDecibels.toDouble(),
          params.maxDecibels.toDouble(),
        );
        await bands[i].setGain(clamped);
      }
    } catch (_) {
      _messageController.add('Equalizer is not available on this device');
    }
  }

  Future<void> setEqualizerEnabled(bool enabled) async {
    try {
      await equalizer.setEnabled(enabled);
    } catch (_) {}
  }

  /// Bass boost via loudness enhancer target gain (dB).
  Future<void> setBassBoost(double gainDb) async {
    try {
      await loudnessEnhancer.setEnabled(gainDb > 0);
      await loudnessEnhancer.setTargetGain(gainDb);
    } catch (_) {}
  }

  Future<void> setSpeed(double speed) async {
    try {
      await _player.setSpeed(speed);
    } catch (_) {}
  }

  void setSleepTimer(Duration? duration) {
    _sleepTimer?.cancel();
    if (duration == null) return;
    _sleepTimer = Timer(duration, () async {
      await pause();
      _messageController.add('Sleep timer: playback paused');
    });
  }

  void _broadcastState() {
    playbackState.add(
      playbackState.value.copyWith(
        controls: [
          MediaControl.skipToPrevious,
          if (_player.playing) MediaControl.pause else MediaControl.play,
          MediaControl.skipToNext,
        ],
        systemActions: const {
          MediaAction.seek,
          MediaAction.seekForward,
          MediaAction.seekBackward,
        },
        androidCompactActionIndices: const [0, 1, 2],
        processingState: const {
          ProcessingState.idle: AudioProcessingState.idle,
          ProcessingState.loading: AudioProcessingState.loading,
          ProcessingState.buffering: AudioProcessingState.buffering,
          ProcessingState.ready: AudioProcessingState.ready,
          ProcessingState.completed: AudioProcessingState.completed,
        }[_player.processingState]!,
        playing: _player.playing,
        updatePosition: _player.position,
        bufferedPosition: _player.bufferedPosition,
        speed: _player.speed,
        queueIndex: _index,
        shuffleMode: _shuffle
            ? AudioServiceShuffleMode.all
            : AudioServiceShuffleMode.none,
        repeatMode: _repeatMode,
      ),
    );
  }

  @override
  Future<void> onTaskRemoved() async {
    await stop();
  }
}
