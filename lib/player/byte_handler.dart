import 'dart:async';
import 'dart:math';
import 'dart:io' show File, Platform;

import 'package:audio_service/audio_service.dart';

import 'resume_point.dart';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';

import '../automix/automix_service.dart';
import '../automix/order.dart';
import '../automix/planner.dart';
import '../core/cover_cache.dart';
import '../core/innertube.dart';
import '../core/lock_art.dart';
import '../core/models.dart';
import '../data/webdav.dart';
import '../core/streams.dart';
import '../data/library.dart';
import '../data/settings.dart';
import 'equalizer.dart';
import 'chunked_source.dart';
import 'crossfade.dart';
import 'media_session_bridge.dart';
import 'queue.dart' as q;
import '../data/audio_format.dart';

enum SleepMode { off, timer, endOfTrack }

/// A smooth clock for the UI (lyrics, progress bar): interpolates between
/// player position updates so animations run at full frame rate.
class PositionClock {
  PositionClock({int Function()? wallNow})
    : _wallNow = wallNow ?? (() => DateTime.now().millisecondsSinceEpoch);
  final int Function() _wallNow;
  int _baseMs = 0;
  int _baseAt = 0;
  bool playing = false;
  double speed = 1;

  /// Rate multiplier that eases the clock onto the deck's reported
  /// position (see [set]); 1 = no correction running.
  double _slew = 1;
  double get slewRate => _slew;

  void set(int posMs, {bool? playing, double? speed, bool hard = false}) {
    // Clock slew (2.0.14): browsers/decks report position coarsely and
    // late. Re-basing on every report made lyrics/timestamp jump (and the
    // old small-backwards ignore left the clock running ahead forever).
    // While playing, a report within 1.5 s of the clock does not move the
    // displayed position at all: the clock's rate is nudged (max ±8%) so
    // it converges on the report over the next second or so, forwards or
    // backwards, with no visible jump and never going backwards.
    // Seeks, pauses, song changes and big corrections pass hard / jump
    // far and still apply at once.
    if (!hard && playing == true && this.playing) {
      final now = nowMs;
      final error = posMs - now;
      if (error.abs() <= 1500) {
        if (speed != null) this.speed = speed;
        _baseMs = now;
        _baseAt = _wallNow();
        _slew = error.abs() < 40
            ? 1
            : (1 + error / 5000).clamp(0.92, 1.08).toDouble();
        return;
      }
    }
    _baseMs = posMs;
    _baseAt = _wallNow();
    _slew = 1;
    if (playing != null) this.playing = playing;
    if (speed != null) this.speed = speed;
  }

  int get nowMs {
    if (!playing) return _baseMs;
    return _baseMs + ((_wallNow() - _baseAt) * speed * _slew).round();
  }
}

/// The media notification and lock-screen player (Android). The art is
/// never scaled down here: the lock screen card gets the full square file.
/// The notification itself is public on the lock screen (audio_service sets
/// VISIBILITY_PUBLIC; MainActivity makes the channel public too), and a tap
/// opens Byte on the Now Playing screen (see the shell).
const byteAudioConfig = AudioServiceConfig(
  androidNotificationChannelId: 'com.apurbalaskar.byte.playback',
  androidNotificationChannelName: 'Music playback',
  androidNotificationChannelDescription: 'The song playing, with its controls, on the lock screen and in notifications',
  androidNotificationIcon: 'drawable/ic_stat_byte',
  // 1.4.5 (Apurba: "song off ho phir bhi lock screen mein show karna chahiye"):
  // paused = the notification stays with its play button and can be swiped
  // away; the service itself stays in the foreground for 10 min after a pause
  // (packages/audio_service/BYTE_CHANGES.md) so Android doesn't close Byte.
  androidNotificationOngoing: false,
  androidStopForegroundOnPause: true,
  androidNotificationClickStartsActivity: true,
  androidShowNotificationBadge: false,
  artDownscaleWidth: null,
  artDownscaleHeight: null,
  preloadArtwork: false,
);

/// What the lock screen / notification may ask for besides its buttons:
/// [MediaAction.seek] makes the lock-screen seek bar draggable.
const lockScreenActions = {
  MediaAction.seek,
  MediaAction.seekForward,
  MediaAction.seekBackward,
  MediaAction.skipToQueueItem,
  MediaAction.playPause,
};

MediaItem mediaItemFor(Item it) => MediaItem(
  id: it.id,
  title: it.title,
  artist: it.artistLine.isEmpty ? null : it.artistLine,
  album: it.album,
  duration: it.durationSec == null ? null : Duration(seconds: it.durationSec!),
  artUri: _artUri(it),
  extras: {'item': it.encode()},
);

/// The lock screen / notification / car picture: a square file on the
/// phone (≥720 px, see [LockArt]) once it's made; until then the big web
/// picture (1080 px), so the card is never empty while it downloads.
Uri? _artUri(Item it) {
  final f = LockArt.existing(it);
  if (f != null) return Uri.file(f.path);
  final t = it.thumbAt(1080);
  if (t == null || t.isEmpty) return null;
  if (t.startsWith('/')) return Uri.file(t);
  return Uri.tryParse(t);
}

/// Makes the square lock-screen picture for [it] (any song: web cover,
/// YouTube frame or a song on the phone).
Future<File?> squareArtFor(Item it) => LockArt.make(it);

/// Byte's player: two decks (for real crossfade and gapless hand-off),
/// the queue, background media session, sleep timer and speed.
/// Another device playing Byte's queue (a Cast speaker or TV).
abstract class RemoteOutput {
  String get remoteName;
  bool get remotePlaying;
  int get positionMs;
  Duration? get remoteDuration;
  Future<void> load(Item it, {Duration? startAt});
  Future<void> remotePlay();
  Future<void> remotePause();
  Future<void> remoteSeek(Duration d);
  Future<void> remoteVolume(double v);
}

class ByteAudioHandler extends BaseAudioHandler with QueueHandler, SeekHandler {
  final StreamResolver resolver;
  final InnerTube yt;
  final Library library;
  final Settings settings;
  final q.PlayQueue queueModel = q.PlayQueue();
  final PositionClock clock = PositionClock();

  final ValueNotifier<Item?> current = ValueNotifier(null);
  final ValueNotifier<String?> error = ValueNotifier(null);
  final ValueNotifier<bool> loading = ValueNotifier(false);

  /// The load the person paused while it was still fetching: that song
  /// loads but does not start (2.0.4 QA: Pause during "Loading stream…"
  /// used to be ignored and the song started anyway; Play during the
  /// fetch used to resume the OLD song). Token-based, so a newer tap
  /// makes it stale by itself.
  int _heldLoadToken = -1;
  bool get _loadHeld => loading.value && _heldLoadToken == _loadToken;
  final ValueNotifier<int> queueVersion = ValueNotifier(0);

  /// Set while a Cast device plays the queue; the phone stays quiet.
  RemoteOutput? remote;
  Timer? _remoteTick;
  final ValueNotifier<AudioStream?> currentStream = ValueNotifier(null);

  /// Stream info by song id, remembered when a source is resolved so a
  /// prepared/crossfaded start can publish it. The web path never set
  /// [currentStream] at all, so Stats-for-nerds showed "Loading stream…"
  /// forever while the song played (Apu's video, 18 Dec).
  final Map<String, AudioStream> _streamFor = {};

  void _noteStream(Item it, AudioStream s) {
    _streamFor[it.id] = s;
    if (_streamFor.length > 40) _streamFor.remove(_streamFor.keys.first);
    if (identical(it, current.value) || it.id == current.value?.id)
      currentStream.value = s;
  }

  final ValueNotifier<(SleepMode, DateTime?)> sleep = ValueNotifier((
    SleepMode.off,
    null,
  ));

  late AudioPlayer _cur;
  late AudioPlayer _idle;

  /// Builds a fresh deck (same wiring as the constructor's decks).
  late final AudioPlayer Function() _makePlayer;

  final Map<AudioPlayer, List<StreamSubscription>> _deckSubs = {};

  void _wireDeck(AudioPlayer p) {
    final subs = _deckSubs[p] = [];
    subs.add(
      p.playbackEventStream.listen((e) {
        // Raw platform position: just_audio's `position`/`playing`
        // interpolate from intent, so a silently dropped play() still
        // "advances" — the event's own updatePosition is the truth
        // (thumbnail showed, timestamp ran, no sound: 2.0.13).
        _eventPosMs[p] = e.updatePosition.inMilliseconds;
        _eventAtMs[p] = DateTime.now().millisecondsSinceEpoch;
        _broadcast(p);
      }, onError: (Object e, StackTrace st) => _onPlayerError(p, e)),
    );
    // just_audio 0.10 reports a stream that breaks mid-song here (not as a
    // stream error), so this is what catches a dropped connection.
    subs.add(p.errorStream.listen((e) => _onPlayerError(p, e)));
    subs.add(p.playerStateStream.listen((s) => _onPlayerState(p, s)));
  }

  /// A load that timed out leaves the player/element wedged: every
  /// later setAudioSource queues behind the hung load and recovery
  /// never sounds (Apu 2.0.28: gaana 0:00 par atka). Abandon that
  /// deck and continue on a fresh one; the old deck's events are
  /// ignored by the p != _cur guards.
  /// Web: mark the wedged element retired so the JS bridge hands the
  /// SAME (iOS-unlocked) element to the fresh deck instead of a new,
  /// never-unlocked one lock-screen play() gets refused on (2.0.30).
  void Function() webRetireElement = () =>
      MediaSessionBridge.retireAudioElement();

  /// Fresh deck created (Audio Lab re-attaches its effects to it).
  void Function(AudioPlayer fresh)? onFreshDeck;

  void _replaceCurDeck() {
    final old = _cur;
    if (webLockMode) {
      try {
        webRetireElement();
      } catch (_) {}
    }
    final fresh = _makePlayer();
    _wireDeck(fresh);
    _cur = fresh;
    if (identical(_idle, old)) _idle = fresh;
    _deckFile.remove(old);
    _deckEq.remove(old);
    _cutNow.remove(old);
    _eventPosMs.remove(old);
    _eventAtMs.remove(old);
    _deckReady = false;
    // Pitch/AudioLab settings live on the deck: carry pitch over now
    // (speed/volume are re-applied by the load path), tell Audio Lab.
    if (_pitch != 1) unawaited(fresh.setPitch(_pitch).catchError((_) {}));
    try {
      onFreshDeck?.call(fresh);
    } catch (_) {}
    // Listener leak: the abandoned deck's subscriptions die with it.
    for (final sub in _deckSubs.remove(old) ?? const <StreamSubscription>[]) {
      unawaited(sub.cancel().catchError((_) {}));
    }
    unawaited(
      old
          .dispose()
          .timeout(const Duration(seconds: 2), onTimeout: () {})
          .then((_) {}, onError: (_) {}),
    );
  }
  final List<StreamSubscription> _subs = [];
  Timer? _tick;
  Item? _preparedOnIdle;
  bool _fading = false;
  int _fadeStartAt = 0;
  int _fadeMs = 0;
  AudioPlayer? _fadingOut;
  double _outGain = 1;
  int _loadToken = 0;

  /// Which load the current deck's source belongs to, and whether that
  /// source has reported ready. Until both match the current load, the
  /// deck still reports the PREVIOUS song's position/duration (worst on
  /// web, where the old audio element keeps its clock while the new
  /// stream buffers): the UI clock stays frozen at the new song's start
  /// and nothing notes the old position under the new song (Apu's video
  /// 18 Dec: next song showed 0:34 advancing from the previous song).
  int _deckToken = -1;
  bool _deckReady = false;
  bool get _deckIsCurrent => _deckToken == _loadToken && _deckReady;

  /// Songs played or suggested since Byte started (for "Don't repeat songs").
  final Set<String> sessionSeen = {};

  /// Changes every time a song starts (used to count plays).
  int get playToken => _loadToken;
  bool _extendingRadio = false;

  /// iPhone Safari lock-screen mode (web): the next song must start on the
  /// SAME audio element that is already playing — a second, never-unlocked
  /// element's play() is refused in the background, and a silence gap lets
  /// iOS suspend the page before the next song loads (Apu's video 18 Dec:
  /// lock screen mein agla gaana chalta hi nahi tha). Tests flip this on.
  bool webLockMode = kIsWeb;

  /// Is the page hidden (lock screen / background)? Tests override.
  bool Function() pageHidden = () => MediaSessionBridge.hidden;

  /// Real web <audio> element state (posMs/paused/readyState) via the
  /// JS bridge; tests override. Null off-web / no element yet.
  ({int posMs, bool paused, int readyState, String src})? Function() webAudioState = () =>
      MediaSessionBridge.audioState();

  /// The listener wants music playing (not paused/stopped by hand). On
  /// returning to the app, a wanted-but-silent player resumes/advances.
  bool _wantPlaying = false;
  bool get wantPlaying => _wantPlaying;

  /// What the lock screen is told: playing intent, synced at once on
  /// play/pause (tests assert this exact state).
  bool get lockPlaying => _wantPlaying && !_userStopped;
  int _lastMediaPushMs = 0;
  int _lastEndedActionMs = 0;

  /// Web: stream URL the current song MUST be sounding from, and the
  /// load token already reloaded once for a src mismatch. Auto-advance
  /// switched UI+lyrics to Samjhawan while Binte Dil kept sounding
  /// (Apu video 19:15): nothing verified the element's currentSrc
  /// actually changed, and the old deck was never paused on the
  /// same-deck path while the new link was fetched.
  String? _expectedWebSrc;
  int _srcReloadToken = -1;

  /// File key of the song sounding BEFORE this load. After loading
  /// the next song, an element still on this key is the previous
  /// song sounding under the new thumbnail/lyrics (Apu 2.0.23) —
  /// proof, not a guess, whatever the redirect/owner maps say.
  String? _prevWebSrcKey;

  /// Test hook: synchronous JS silence of every element.
  void Function() webSilenceAll = () => MediaSessionBridge.silenceAll();

  bool _srcMatches(String actual) {
    final want = _expectedWebSrc;
    if (want == null || want.isEmpty || actual.isEmpty) return true;
    if (actual == want) return true;
    try {
      if (Uri.decodeFull(actual) == Uri.decodeFull(want)) return true;
      // Same file, re-signed query / other CDN host / other quality:
      // the element IS on the current song. Treating it as a mismatch
      // paused + reloaded the song from zero — a repeat of its own.
      if (_webUrlKey(Uri.parse(actual)) == _webUrlKey(Uri.parse(want)))
        return true;
      // A redirect (proxy -> googlevideo, CDN edge) legitimately
      // changes currentSrc beyond recognition. Only a src known to
      // belong to a DIFFERENT song proves the old song is sounding;
      // anything else must not restart the current song.
      // Still on the PREVIOUS song's file = old song sounding.
      if (_prevWebSrcKey != null &&
          _webUrlKey(Uri.parse(actual)) == _prevWebSrcKey)
        return false;
      final owner = _webUrlOwner[_webUrlKey(Uri.parse(actual))];
      return owner == null || owner == current.value?.id;
    } catch (_) {
      return true; // unparseable: never guess-restart a sounding song
    }
  }

  void _setExpectedWebSrc(String? url) {
    _expectedWebSrc = url;
    if (url != null && url.isNotEmpty && current.value != null) {
      try {
        _noteWebUrl(Uri.parse(url), current.value!.id);
      } catch (_) {}
    }
    if (webLockMode) MediaSessionBridge.setExpectedSrc(url);
  }

  /// After a web load, prove the element switched: wait briefly for
  /// currentSrc to leave the previous song's file / reach the new
  /// one. Still SOUNDING the old file after the wait = throw, so the
  /// fresh-link retry runs with the old song silent — never play
  /// the previous song under the next title (Apu 2.0.23).
  /// A PAUSED element still reporting the previous file is not
  /// sounding it: after a natural end currentSrc lags until the new
  /// play() lands, and failing that as a load error skipped the
  /// whole queue song by song (Apu 2.0.24, 20 Dec). The post-play
  /// check in _playDeckNow catches an element that then actually
  /// sounds the previous song.
  Future<void> _verifyWebSrcSwitched() async {
    if (!webLockMode || _expectedWebSrc == null) return;
    for (var i = 0; i < 4; i++) {
      final st = webAudioState();
      if (st == null || st.src.isEmpty) return; // no truth signal
      if (_srcMatches(st.src)) return;
      if (st.paused) return; // not sounding the old song; play decides
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    final st = webAudioState();
    if (st != null && st.src.isNotEmpty && !st.paused && !_srcMatches(st.src)) {
      webSilenceAll();
      throw StateError('audio element still on previous song');
    }
  }

  final ByteEqualizer? equalizer;

  /// Automix: fetches + analyses upcoming songs for DJ-style blends.
  final AutomixService? automix;

  /// Each deck's own Android equalizer (Automix bass swap).
  final Map<AudioPlayer, AndroidEqualizer> _deckEq = {};

  /// The file each deck is playing, when it's a file (iPhone bass swap key).
  final Map<AudioPlayer, String> _deckFile = {};

  ByteAudioHandler({
    required this.resolver,
    required this.yt,
    required this.library,
    required this.settings,
    AudioPlayer Function()? playerFactory,
    this.equalizer,
    this.automix,
  }) {
    final eq = equalizer;
    final make =
        playerFactory ??
        () {
          final deckEq = eq != null && !eq.ios && ByteEqualizer.android
              ? eq.create()
              : null;
          // No player-wide user agent: it would replace each stream's own
          // (just_audio puts the player's agent over the source's headers).
          final p = AudioPlayer(
            useProxyForRequestHeaders: false,
            // Bigger Android buffer: mobile-data hiccups shouldn't run the
            // song dry midway (2.0).
            audioLoadConfiguration: const AudioLoadConfiguration(
              androidLoadControl: AndroidLoadControl(
                minBufferDuration: Duration(seconds: 60),
                maxBufferDuration: Duration(minutes: 3),
                bufferForPlaybackDuration: Duration(milliseconds: 1500),
                bufferForPlaybackAfterRebufferDuration: Duration(seconds: 4),
              ),
            ),
            audioPipeline: deckEq != null
                ? AudioPipeline(androidAudioEffects: [deckEq])
                : null,
          );
          if (deckEq != null) _deckEq[p] = deckEq;
          return p;
        };
    _makePlayer = make;
    _cur = make();
    // 2.0.22 web: ONE player = ONE <audio> element. The second deck
    // (prepared/crossfade) kept replaying the first song on iPhone
    // despite every guard; web now has no second deck to swap to.
    _idle = kIsWeb ? _cur : make();
    for (final p in {_cur, _idle}) {
      _wireDeck(p);
    }
    _tick = Timer.periodic(const Duration(milliseconds: 250), (_) => _onTick());
    if (kIsWeb) {
      MediaSessionBridge.onAction = (a, seek) =>
          handleMediaAction(a, seekSeconds: seek);
      MediaSessionBridge.install();
    }
    queueModel.repeat =
        q.RepeatMode.values[(library.get('repeat') as int?) ?? 0];
    queueModel.setShuffle(library.get('shuffle') == true);
  }

  AudioPlayer get activePlayer => _cur;

  /// Both players (Audio Lab attaches its effects to each).
  List<AudioPlayer> get decks => identical(_cur, _idle) ? [_cur] : [_cur, _idle];

  /// Audio Lab: fade length on pause / play / skip (0 = off).
  int Function() pauseFadeMs = () => 0;

  /// Audio Lab: true = play these two songs back to back with no blend
  /// ("Keep gapless albums intact").
  bool Function(Item a, Item b) keepTogether = (_, _) => false;

  double _pitch = 1;
  Future<void> setPitch(double pitch) async {
    _pitch = pitch.clamp(0.25, 4.0);
    for (final p in decks) {
      try {
        await p.setPitch(_pitch);
      } catch (_) {}
    }
  }

  // During the pause between songs the next one waits at its start (the
  // deck may still hold the song that just ended).
  // While a tapped song loads, the deck still holds the old one: position
  // and duration are the NEW song's (the frozen clock / its known length),
  // never the old song's (2.0.4 QA).
  Duration get position =>
      _restoredAt ??
      (loading.value || !_deckIsCurrent
          ? Duration(milliseconds: clock.nowMs)
          : (inGap && !_gapLoaded ? Duration.zero : _cur.position));

  /// Buffered spot of the CURRENT song only (never the previous deck's).
  Duration get bufferedPosition => _deckIsCurrent
      ? _cur.bufferedPosition
      : Duration(milliseconds: clock.nowMs);
  Duration? get duration =>
      remote?.remoteDuration ??
      (!_deckIsCurrent && current.value?.durationSec != null
          ? Duration(seconds: current.value!.durationSec!)
          : _cur.duration) ??
      (current.value?.durationSec == null
          ? null
          : Duration(seconds: current.value!.durationSec!));
  bool get playing => remote != null
      ? remote!.remotePlaying
      : (_cur.playing ||
            inGap ||
            (loading.value &&
                !_loadHeld &&
                !(_gapToken == _loadToken && _gapHeld)));

  /// 2.0.28 stutter: a streamed (not local/downloaded) song is playing,
  /// so background fetches must yield bandwidth to it.
  bool get streamingNow {
    final it = current.value;
    return remote == null && playing && it != null && !it.isLocal && !library.isDownloaded(it.id);
  }

  bool get bufferingNow =>
      _cur.processingState == ProcessingState.buffering || _cur.processingState == ProcessingState.loading;

  /// Is sound actually coming out (false during the pause between songs)?
  /// Listen together follows this, so guests start with the host.
  bool get audible => remote != null
      ? remote!.remotePlaying
      : (_cur.playing && _cur.processingState != ProcessingState.completed);

  // ── 1.4.5: a short silence between songs ──────────────────────────────
  /// Apurba: "ek song khatam hone ke baad dusra song turant suru ho ja raha
  /// hai, thoda 2-3 sec baad next song play karna". When a song ends on its
  /// own and no blend is set (Crossfade 0, Automix off), the next one
  /// starts after this much silence. Next / Play / tapping a song skip it,
  /// Pause cancels it. 0 = the old instant hand-off.
  Duration autoAdvanceGap = const Duration(milliseconds: 2500);

  /// The timer the gap waits on (a fake clock in tests).
  Timer Function(Duration, void Function()) gapTimer = Timer.new;

  /// true while the next song waits out the gap (it already shows).
  final ValueNotifier<bool> waitingForNext = ValueNotifier(false);

  Timer? _gapT;
  int _gapToken = -1; // the play the gap belongs to
  bool _gapLoaded = false; // its song is loaded and only waits for the timer
  bool _gapHeld =
      false; // paused during the gap (or loaded paused): don't start

  // ── 1.4.5 party sync (listen_together.dart) ─────────────────────────
  /// When the waiting next song starts by itself (null: not waiting).
  DateTime? gapEndsAt;

  /// Listen together closes a small drift by playing this deck a touch
  /// faster or slower (0.98–1.02) for a moment; the person's speed setting
  /// is kept (it's multiplied, never saved).
  Future<void> setPartyRate(double r) async {
    if (remote != null || _fading || _ease != null)
      return; // a blend owns the speed
    try {
      await _cur.setSpeed(settings.speed * r.clamp(0.98, 1.02));
    } catch (_) {}
  }

  /// Counts real seeks (the person, the lock screen, the party). Listen
  /// together watches this instead of guessing seeks from position jumps:
  /// a backend whose position updates coarsely or blips to 0 (desktop) was
  /// read as "the host seeked" and pulled every guest back.
  final ValueNotifier<int> seeks = ValueNotifier(0);
  // ── end party sync ───────────────────────────────────────────────────

  /// The next song is showing and will start by itself after the gap.
  bool get inGap => _gapToken >= 0 && _gapToken == _loadToken && !_gapHeld;

  /// The silence to leave between [ended] and [next] when one ends on its own.
  Duration? _gapBetween(Item? ended, Item? next) {
    if (webLockMode) return null; // single element: ended -> next, no gap state
    if (autoAdvanceGap <= Duration.zero || remote != null) return null;
    // Lock screen / background on web: no silence gap — once the audio
    // stops, iOS suspends timers and fetches and the next song never
    // starts. Hand off immediately while the session is alive.
    if (webLockMode && pageHidden()) return null;
    // A crossfade set by hand overlaps as before (Automix no longer overlaps).
    if (!_automixOn && settings.crossfadeSeconds > 0) return null;
    if (ended != null && next != null && keepTogether(ended, next))
      return null; // gapless album
    return autoAdvanceGap;
  }

  void _beginGap(Duration d, int token, {bool held = false}) {
    _gapT?.cancel();
    _gapToken = token;
    _gapLoaded = false;
    _gapHeld = held;
    _gapT = held ? null : gapTimer(d, _gapElapsed);
    gapEndsAt = held ? null : DateTime.now().add(d); // party: shared start time
    waitingForNext.value = !held;
  }

  void _clearGap() {
    _gapT?.cancel();
    _gapT = null;
    gapEndsAt = null;
    _gapToken = -1;
    _gapLoaded = false;
    _gapHeld = false;
    waitingForNext.value = false;
  }

  void _gapElapsed() {
    _gapT = null;
    if (_gapToken != _loadToken || _gapToken < 0) {
      _clearGap();
      return;
    }
    if (_gapHeld) return;
    waitingForNext.value = false;
    if (_gapLoaded) {
      _clearGap();
      _playDeck(_loadToken);
    }
    // still loading: the load starts it the moment it's ready
  }

  /// Where a freshly loaded song would start: now, or after the gap.
  void _startLoaded(int token) {
    if (token != _loadToken) return; // a newer tap superseded this load
    if (_heldLoadToken == token) {
      // Paused while it fetched: loaded and ready, but stays paused.
      _heldLoadToken = -1;
      _clearGap();
      clock.set(clock.nowMs, playing: false);
      _broadcast(_cur);
      return;
    }
    if (token == _gapToken) {
      if (_gapHeld) {
        _clearGap();
        _broadcast(_cur);
        return;
      }
      if (_gapT != null) {
        _gapLoaded = true;
        _broadcast(_cur);
        return;
      }
      _clearGap();
    }
    _playDeck(token);
  }

  /// Starts the loaded deck and checks it really started: on web a play()
  /// issued while the new stream is still buffering can be dropped, which
  /// left the previous song sounding / the new one silent. One retry once
  /// the deck reports ready; a newer tap (token change) cancels it.
  void _playDeck(int token, {int attempt = 0}) {
    if (attempt > 0) {
      // just_audio thinks it is already playing (intent), so a plain
      // play() again may never reach the platform element that dropped
      // the first one. Pause first to reset intent, then play for real.
      final deck = _cur;
      unawaited(
        deck.pause().then((_) {
          if (token == _loadToken && _wantPlaying && _cur == deck) {
            _playDeckNow(token, attempt: attempt);
          }
        }, onError: (_) => _playDeckNow(token, attempt: attempt)),
      );
      return;
    }
    _playDeckNow(token, attempt: attempt);
  }

  void _playDeckNow(int token, {int attempt = 0}) {
    _cur.play().then(
      (_) {},
      onError: (_) {
        // Web/lock screen: a refused play() (element not yet unlocked,
        // page half-suspended) gets a few spaced retries while this load
        // is still the wanted one — one 400 ms retry was not enough.
        final delays = webLockMode ? const [400, 1500, 4000] : const [400];
        if (attempt < delays.length && token == _loadToken && _wantPlaying) {
          Future<void>.delayed(Duration(milliseconds: delays[attempt]), () {
            if (token == _loadToken && !_cur.playing && _wantPlaying)
              _playDeck(token, attempt: attempt + 1);
          });
        }
      },
    );
    // 2.0.13 bug hunt (Apu: dusre gaane ka thumbnail aata hai, play nahi
    // hota): a play() can also be dropped SILENTLY — no error, the future
    // just never starts sound (web element still buffering, iOS refusing
    // in background). The error retry above never fired and nothing else
    // noticed: metadata/thumbnail of the next song showed, silence forever.
    // Verify it really started, independently of the play() future (which
    // only completes when playback ends/pauses), and retry if it didn't.
    if (attempt < 4) {
      // just_audio's `playing` is intent, not sound: it reads true even
      // when the platform dropped the play. Position advancing is proof
      // — but ONLY a truthful position. On web just_audio_web emits no
      // playback event on timeupdate (only progress/state changes), so
      // _eventPosMs stays frozen during perfectly healthy playback;
      // judging by it pause/play-nudged a sounding song every ~900 ms
      // (Apu: music ruk ruk ke chal raha hai, 2.0.13/2.0.14). On web the
      // JS bridge reads currentTime/paused off the element itself:
      // not-paused = sounding, never interrupt it. A dropped play
      // leaves the element paused — that, and only that, retries.
      final deck = _cur;
      final posAtCall = _eventPosMs[deck] ?? 0;
      final webPosAtCall = webLockMode ? (webAudioState()?.posMs ?? -1) : -1;
      Future<void>.delayed(
        Duration(milliseconds: webLockMode ? 1800 : 900),
        () {
          if (token != _loadToken ||
              !_wantPlaying ||
              loading.value ||
              inGap ||
              _fading ||
              _deckToken != token ||
              _cur != deck ||
              _cur.processingState == ProcessingState.completed ||
              _cur.processingState == ProcessingState.idle ||
              _cur.processingState == ProcessingState.buffering ||
              _cur.processingState == ProcessingState.loading) {
            return;
          }
          if (webLockMode) {
            final st = webAudioState();
            if (st == null) return; // no truth signal: never guess-pause
            // Element sounding a DIFFERENT stream than the current
            // song = previous song still playing under the new title.
            // Pause it and reload the current song fresh, once.
            // Paused on a lagging currentSrc is a dropped play, not
            // the old song sounding: retry play below, never reload
            // into the skip chain (Apu 2.0.24 sab skip).
            if (st.src.isNotEmpty && !st.paused && !_srcMatches(st.src)) {
              webSilenceAll();
              unawaited(_cur.pause().then((_) {}, onError: (_) {}));
              if (_srcReloadToken != token && current.value != null) {
                _srcReloadToken = token;
                unawaited(_handleLoadError(
                  current.value!,
                  StateError('audio element on previous song'),
                  Duration.zero,
                ));
              }
              return;
            }
            // Not paused = the element is sounding (deck/token guards
            // above pin it to this load; a frozen-but-not-paused stall
            // is the watchdog's 6 s job, not a 1.8 s guess). Only a
            // paused element proves the play() was dropped.
            if (!st.paused) return;
            // Position badh raha hai = gaana baj raha hai, paused
            // report pal-bhar ka hai: pause/play retry cycle mat banao.
            if (webPosAtCall >= 0 && st.posMs > webPosAtCall + 500) return;
            _playDeck(token, attempt: attempt + 1);
            return;
          }
          if ((_eventPosMs[deck] ?? 0) - posAtCall < 200) {
            _playDeck(token, attempt: attempt + 1);
          }
        },
      );
    }
  }

  // 2.0.13: silent-deck watchdog state (see _onTick).
  DateTime? _silentSince;
  int _silentNudges = 0;
  int _silentToken = -1;
  int _silentPosMs = -1;
  final Map<AudioPlayer, int> _eventPosMs = {};
  final Map<AudioPlayer, int> _eventAtMs = {};

  /// Lock-screen / Media Session taps (web bridge) and visibility changes.
  /// Public so tests can drive the exact lock-screen path.
  void handleMediaAction(String action, {double? seekSeconds}) {
    switch (action) {
      case 'play':
        unawaited(play());
      case 'pause':
        unawaited(pause());
      case 'nexttrack':
        unawaited(skipToNext());
      case 'previoustrack':
        unawaited(skipToPrevious());
      case 'seekto':
        if (seekSeconds != null)
          unawaited(seek(Duration(milliseconds: (seekSeconds * 1000).round())));
      case 'seekforward':
        unawaited(
          seek(position + Duration(seconds: (seekSeconds ?? 10).abs().round())),
        );
      case 'seekbackward':
        unawaited(
          seek(position - Duration(seconds: (seekSeconds ?? 10).abs().round())),
        );
      case 'stop':
        unawaited(stop());
      case 'ended':
        // The web audio element itself reported the end (JS bridge):
        // advance even if just_audio's completed event was coalesced
        // in the background. Guards keep it to exactly one advance:
        // a stray duplicate 'ended' right after the hand-off (old
        // element + new element both reporting) must not skip again.
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        if (_wantPlaying &&
            !_ending &&
            _endedToken != _loadToken &&
            !loading.value &&
            nowMs - _lastEndedActionMs > 1500) {
          _lastEndedActionMs = nowMs;
          unawaited(_onTrackEnded());
        }
      case 'visible':
        _resumeIfWanted();
      case 'hidden':
        // Lock screen / home / tab closing: save song+spot+queue NOW
        // (synchronous localStorage mirror on web) so reopening after
        // iOS kills the page resumes exactly here.
        saveResumePoint();
        // Song ended in foreground, user locks/home-switches during the
        // 2.5s gap: timers/tick get suspended, next song would strand
        // silent on the lock screen. Flush the gap NOW while awake.
        if (inGap && _wantPlaying) _gapElapsed();
        // Going to the lock screen: make sure the next song is already
        // resolved + buffering while the page is still awake.
        _prefetchNextWeb(); // link only; no second deck on web (2.0.22)
        _pushMediaSession(force: true);
    }
  }

  /// Back in the app (or lock screen woke the page): if music was wanted
  /// but iOS froze it — gap timer suspended, song ended unheard, deck
  /// paused by the system — carry on without a tap.
  void _resumeIfWanted() {
    if (!_wantPlaying || remote != null || current.value == null) return;
    if (inGap) {
      _gapElapsed();
      return;
    }
    if (loading.value) return; // a load is already running
    if (_cur.processingState == ProcessingState.completed) {
      if (_endedToken != _loadToken && !_ending) unawaited(_onTrackEnded());
      return;
    }
    if (!_cur.playing && _cur.processingState != ProcessingState.idle) {
      _playDeck(_loadToken);
    } else if (_cur.processingState == ProcessingState.idle &&
        _deckToken == _loadToken) {
      unawaited(
        _playCurrent(startAt: _resumeAt(current.value!, _lastGoodPosition)),
      );
    }
    _pushMediaSession(force: true);
  }

  int _ticksSinceRefresh = 0;
  String? _lastBcKey;
  int _lastBcPosMs = 0;
  int _lastBcAtMs = 0;
  double _lastBcSpeed = 0;

  /// 2.0.26 (Apu): har 5 second web app apne aap refresh — page reload
  /// NAHI (music ruk jayega), sirf state asal <audio> element se sync:
  /// title/thumbnail/lyrics (current + mediaItem), position clock,
  /// play/pause aur lock media session. UI purane gaane par atka hai
  /// aur element dusra gaana BAJA raha hai toh UI ko audio ke hisaab
  /// se sahi karo; audio sahi hai toh sirf UI refresh — gaana
  /// restart/skip kabhi nahi. Loading/gap/fade mein haath nahi:
  /// wahan UI jaan-boojh kar naye gaane par hai aur element purana
  /// (paused) dikha sakta hai, use stale maan-na 2.0.24 skip bug tha.
  /// Maujooda 250ms tick par chalta hai (20 tick = 5s): naya timer
  /// nahi, leak/duplicate nahi, lite.
  void refreshNowState() {
    if (!webLockMode || remote != null || current.value == null) return;
    if (loading.value || inGap || _fading) return;
    final st = webAudioState();
    if (st != null && st.src.isNotEmpty && !st.paused) {
      String? owner;
      try {
        owner = _webUrlOwner[_webUrlKey(Uri.parse(st.src))];
      } catch (_) {}
      if (owner != null && owner != current.value!.id) {
        final order = queueModel.playOrder;
        final idx = order.indexWhere((e) => e.id == owner);
        if (idx >= 0) {
          // Audio sach hai, UI stale tha: sirf UI ko audio par lao.
          queueModel.jumpTo(idx);
          current.value = order[idx];
          currentStream.value = _streamFor[owner];
          _setExpectedWebSrc(st.src);
          _prevWebSrcKey = null;
          _deckToken = _loadToken;
          _deckReady = true;
          clock.set(st.posMs, playing: true, speed: settings.speed, hard: true);
          _publish(mediaItemFor(order[idx]));
          queueVersion.value++;
          _broadcast(_cur);
          _pushMediaSession(force: true);
          return;
        }
      }
    }
    // Audio sahi / unknown: position element se accurate. Play/pause
    // listener ki intent (lockPlaying) hi rahega: element ka pal-bhar
    // ka paused (buffering/system) icon flip karta tha har ~1 sec
    // (Apu video: Control Center pause->play->pause). Asal pause par
    // intent bhi paused hoti hai; dropped play watchdog resume karega,
    // icon stable 'playing' rahega.
    if (st != null && _deckIsCurrent) {
      clock.set(
        st.posMs,
        playing: lockPlaying,
        speed: settings.speed,
        hard: (st.posMs - clock.nowMs).abs() > 1500,
      );
    }
    _broadcast(_cur);
    _pushMediaSession(force: true);
  }

  // Last media-session push, for dedupe (2.0.26 icon-flip fix):
  // playbackState sirf asal change par jaye. Har broadcast par
  // 'playing' re-assert + dusre element ke pause par JS 'paused'
  // = Control Center icon har ~1 sec flip (Apu video).
  String? _lastPushKey;
  int _lastPushPosMs = 0;
  int _lastPushAtMs = 0;

  /// Actual bridge pushes (tests assert no duplicate churn).
  int mediaPushCount = 0;

  /// Push metadata + position to the web Media Session (lock screen).
  void _pushMediaSession({bool force = false}) {
    if (!webLockMode) return;
    final it = current.value;
    if (it == null) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final art = it.thumbAt(512);
    final key = '${it.id}|$lockPlaying|$art|${settings.speed}';
    final posMs = position.inMilliseconds;
    final elapsed = now - _lastPushAtMs;
    final expectedPos = _lastPushPosMs +
        (lockPlaying ? (elapsed * settings.speed).round() : 0);
    if (key == _lastPushKey &&
        elapsed < 5000 &&
        (posMs - expectedPos).abs() < 2000) {
      return; // duplicate: state/position wahi hai, push mat karo
    }
    if (!force && now - _lastMediaPushMs < 900) return;
    _lastMediaPushMs = now;
    _lastPushKey = key;
    _lastPushPosMs = posMs;
    _lastPushAtMs = now;
    mediaPushCount++;
    MediaSessionBridge.update(
      title: it.title,
      artist: it.artistLine,
      album: it.album ?? '',
      artwork: (art != null && art.startsWith('http')) ? art : null,
      // Lock screen shows the listener's intent, synced instantly:
      // playing (or loading the next song to play) = 'playing', hand
      // pause/stop/queue-end = 'paused'. Deck-reported playing lags and
      // flips during buffering/hand-off, which showed the wrong button.
      playing: lockPlaying,
      positionSeconds: position.inMilliseconds / 1000,
      durationSeconds:
          (duration?.inMilliseconds ?? (it.durationSec ?? 0) * 1000) / 1000,
      rate: settings.speed,
    );
  }

  /// Deck commands with a ceiling: a backend that never confirms
  /// (disposed deck, slow Windows mpv, web) must not hang Pause/Play/
  /// Stop — or the lock-screen controls — forever.
  Future<void> _deckCmd(Future<void> f) =>
      f.timeout(const Duration(seconds: 2), onTimeout: () {});

  /// Pause during the gap: the next song stays, but doesn't start.
  bool _holdGap() {
    if (!inGap) return false;
    _gapT?.cancel();
    _gapT = null;
    gapEndsAt = null;
    if (_gapLoaded) {
      _clearGap();
    } else {
      _gapHeld = true; // still loading: load it, don't start it
      waitingForNext.value = false;
    }
    _broadcast(_cur);
    return true;
  }

  Stream<Duration> get positionStream => _cur.positionStream;

  // ── loading sources ──────────────────────────────────────────────────
  Future<AudioQuality> _quality() async {
    try {
      final c = await Connectivity().checkConnectivity();
      _onWifi =
          c.contains(ConnectivityResult.wifi) ||
          c.contains(ConnectivityResult.ethernet);
      if (_onWifi) return settings.wifiQuality;
      return settings.mobileQuality;
    } catch (_) {
      return settings.wifiQuality;
    }
  }

  bool _onWifi = true;

  /// On Wi-Fi (or Ethernet) as of the last song load.
  bool get onWifi => _onWifi;

  Future<bool> _online() async {
    try {
      final c = await Connectivity().checkConnectivity();
      return !(c.length == 1 && c.first == ConnectivityResult.none) &&
          c.isNotEmpty;
    } catch (_) {
      return true;
    }
  }

  /// Resolves when the phone has a connection again (tests swap it).
  Future<void> Function() waitOnline = () async {
    final c = Connectivity();
    bool on(List<ConnectivityResult> r) =>
        r.isNotEmpty && !(r.length == 1 && r.first == ConnectivityResult.none);
    if (on(await c.checkConnectivity())) {
      // Connected but the server didn't answer: try again shortly.
      await Future<void>.delayed(const Duration(seconds: 4));
      return;
    }
    await c.onConnectivityChanged.firstWhere(on);
  };

  // iPhone Safari (web) needs MP4 just like the iOS app: no Opus there.
  // Excluding web handed the resolver an Opus-or-lowest choice on the
  // very phone Apu plays on (2.0.29, itag 139 at 0:00).
  /// iPad Safari reports a desktop (macOS) platform: ask the browser.
  bool Function() appleWeb = () => MediaSessionBridge.isAppleWeb;
  bool get _needsMp4 =>
      defaultTargetPlatform == TargetPlatform.iOS ||
      (kIsWeb && appleWeb());

  /// Web build: the address a song's audio streams from (see lib/web/).
  static Uri Function(String videoId, AudioQuality q)? webPlayUrl;

  /// Web build: direct audio link for a song when the web server cannot
  /// resolve YouTube streams from its own address (see
  /// lib/core/web_stream_fallback.dart). Tried first on the web; the
  /// server play address stays as backup.
  static Future<Uri?> Function(Item it, AudioQuality q)? webFallbackUrl;

  /// Web build: resolve [it]'s link ahead of time (next queue song), so
  /// tapping Next starts instantly instead of waiting on the catalogue.
  static void Function(Item it, AudioQuality q)? webPrefetch;

  /// Web build: drop a cached direct link that failed/was wrong, so a
  /// retry searches fresh instead of replaying the same dead link.
  static Future<void> Function(String id)? webInvalidate;

  /// Web build: catalogue recording identity a song resolved to
  /// (name+artists+duration of the matched catalogue entry). The same
  /// recording exists as several catalogue entries with different
  /// files (live check 19 Dec: Kesariya twice, different hashes), so
  /// file ownership alone cannot catch a later, different song being
  /// matched to the first song's recording — the first song replayed
  /// under the second title on Apu's iPhone in 2.0.20.
  static String? Function(String id)? webMatchId;

  /// Catalogue recording identity -> song id that owns it this session.
  final Map<String, String> _webMatchOwner = {};

  /// Every direct web link handed out this session, link -> song id.
  /// If a different song resolves to a link already known to belong to
  /// another song, the catalogue matched the wrong song — that sounded
  /// like the first song repeating instead of the next one (Apu, 18 Dec).
  /// Remembering only the LAST link was not enough: preparing/prefetching
  /// the next song, a recovery re-resolve, or playing any other song in
  /// between overwrote it, so the collision slipped through and the
  /// first song played again under the second song's title (2.0.18).
  final Map<String, String> _webUrlOwner = {};

  /// Same audio file, different signed query = same song. CDN links are
  /// re-signed on every catalogue search, so exact-string ownership
  /// missed the collision and the first song replayed under the second
  /// title (Apu, 19 Dec: repeat still happening). The file hash in the
  /// path is the identity: host varies between CDN edges and the
  /// _96/_160/_320 suffix is only the quality of the same recording,
  /// so both are stripped (2.0.21 — host+quality in the key let the
  /// same file through at another quality/host).
  static String _webUrlKey(Uri url) => url.path.replaceAll(
    RegExp(r'_(12|48|96|160|320)(\.[a-z0-9]+)$', caseSensitive: false),
    r'$2',
  );

  bool _webUrlBelongsToOther(Uri url, String id) {
    final owner = _webUrlOwner[_webUrlKey(url)];
    return owner != null && owner != id;
  }

  void _noteWebUrl(Uri url, String id) {
    _webUrlOwner[_webUrlKey(url)] = id;
    if (_webUrlOwner.length > 300)
      _webUrlOwner.remove(_webUrlOwner.keys.first);
    final match = webMatchId?.call(id);
    if (match != null && match.isNotEmpty) {
      _webMatchOwner[match] = id;
      if (_webMatchOwner.length > 300)
        _webMatchOwner.remove(_webMatchOwner.keys.first);
    }
  }

  /// A direct link is the wrong song when its file OR its catalogue
  /// recording already belongs to a different song this session.
  bool _webDirectIsWrong(Uri url, String id) {
    // Slowed/lofi upload and its original are different ids but the
    // catalogue rightly gives both the same recording/link — that is
    // not a wrong match (2.0.32 false positive ate the song).
    if (_sameBaseSong(id)) return false;
    if (_webUrlBelongsToOther(url, id)) return true;
    final match = webMatchId?.call(id);
    if (match == null || match.isEmpty) return false;
    final owner = _webMatchOwner[match];
    return owner != null && owner != id;
  }

  /// Addon and SMB songs: the app wires these up (see services.dart).
  Future<AudioSource?> Function(Item it)? externalSource;

  /// Whether sound is going to the phone's own speaker right now.
  bool Function() onPhoneSpeaker = () => false;

  bool get _normalizeNow =>
      settings.normalizeVolume &&
      !(settings.normalizeOffOnSpeaker && onPhoneSpeaker());

  /// Catalogue (JioSaavn) direct link as a source, or null. Shared by
  /// web (first try), Android and Windows (when YouTube resolution or
  /// its stream fails) — ek service dead toh dusri baje, sab platform
  /// (2.0.31). The link was already range-probed alive by the
  /// catalogue resolver; a load failure still alternates services in
  /// recovery via the 'Web' client name in [avoid].
  /// Web session quality cap (2.0.32 stutter): Apple web starts at
  /// 160, a stall-free stretch earns 320 for the next song, two
  /// mid-song stalls step the cap down for the session. The label
  /// always shows the quality actually playing.
  AudioQuality? _webCap;
  int _webStalls = 0;

  AudioQuality _webQuality(AudioQuality want) {
    if (!MediaSessionBridge.isAppleWeb && !webLockMode) return want;
    _webCap ??= AudioQuality.normal;
    return want.index <= _webCap!.index ? want : _webCap!;
  }

  bool _sameBaseSong(String id) {
    final cur = current.value;
    if (cur == null || cur.id != id) return false;
    String base(String t) => t
        .toLowerCase()
        .split('|')
        .first
        .replaceAll(RegExp(r'\b(slowed|reverb|lofi|lo-fi|remix|cover|sped up|nightcore|8d audio|bass boosted)\b'), ' ')
        .replaceAll(RegExp(r'[^a-z0-9 ]'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    final mine = base(cur.title);
    if (mine.isEmpty) return false;
    for (final other in queueModel.playOrder) {
      if (other.id != id && base(other.title) == mine) return true;
    }
    return false;
  }

  Future<AudioSource?> _catalogueSource(Item it, AudioQuality q) async {
    if (webFallbackUrl == null) return null;
    _gains[it.id] =
        _normalizeNow ? (_webGainCache[it.id] ?? _unknownGain) : 1.0;
    kickLoudness(it);
    try {
      var direct =
          await webFallbackUrl!.call(it, q).timeout(const Duration(seconds: 12));
      // A link already known to belong to a DIFFERENT song = wrong
      // catalogue match (just_audio_web does not even reload an
      // element whose src is unchanged, so it simply replays that
      // song from the start). Drop it and search once more; if the
      // fresh search still lands on another song's link, fall through
      // to the next service rather than replaying the wrong song
      // under this title.
      if (direct != null && _webDirectIsWrong(direct, it.id)) {
        await webInvalidate?.call(it.id);
        direct = await webFallbackUrl!
            .call(it, q)
            .timeout(const Duration(seconds: 12));
        if (direct != null && _webDirectIsWrong(direct, it.id)) {
          await webInvalidate?.call(it.id);
          direct = null;
        }
      }
      if (direct == null) return null;
      _noteWebUrl(direct, it.id);
      _noteStream(
        it,
        AudioStream(
          itag: 0,
          url: direct.toString(),
          mime: 'audio/mp4; codecs="mp4a.40.2"',
          bitrate: switch (q) {
            AudioQuality.low => 96000,
            AudioQuality.normal => 160000,
            AudioQuality.high => 320000,
          },
          durationMs:
              it.durationSec == null ? null : it.durationSec! * 1000,
          expiresAt: DateTime.now().add(const Duration(days: 3)),
          client: 'Web',
        ),
      );
      return AudioSource.uri(direct);
    } catch (_) {
      return null;
    }
  }

  Future<AudioSource> _sourceFor(
    Item it, {
    Set<String> avoid = const {},
    AudioQuality? qualityOverride,
  }) async {
    if (it.isAddon || it.isSmb) {
      final s = await externalSource?.call(it);
      if (s == null)
        throw StateError('This source isn\'t set up on this phone');
      _gains[it.id] = _unknownGain;
      return s;
    }
    if (it.isDav) {
      _gains[it.id] = _unknownGain;
      final u = Uri.parse(it.id.substring(4));
      return AudioSource.uri(u, headers: WebDav.headersFor?.call(u));
    }
    if (it.isLocal) {
      _gains[it.id] = _unknownGain;
      return AudioSource.uri(Uri.file(it.id.substring(6)));
    }
    final dl = library.download(it.id);
    final hasDl = dl != null && !kIsWeb && File(dl.path).existsSync();
    if (hasDl && settings.preferDownloads) {
      // A downloaded copy keeps the gain its stream had when known;
      // otherwise reference level, not full blast next to normalized songs.
      _gains[it.id] ??= _unknownGain;
      kickLoudness(it);
      return AudioSource.uri(Uri.file(dl.path));
    }
    // Automix fetched this song ahead of time: play the copy on the phone.
    final cached = _automixOn ? automix!.cachedFile(it.id) : null;
    if (cached != null) {
      final an = automix!.analysisOf(it.id);
      _gains[it.id] = _normalizeNow
          ? (an != null ? loudnessGain(an.loudnessDb) : _unknownGain)
          : 1.0;
      return AudioSource.uri(Uri.file(cached));
    }
    // Web: direct-link fallback first (the web server's own YouTube
    // resolution is refused from its address and answers 502), then the
    // Byte web server finds and streams the audio in one call.
    // webLockMode (not just kIsWeb) so tests can drive the real web
    // source path; in production webLockMode defaults to kIsWeb.
    if ((kIsWeb || webLockMode) && webPlayUrl != null) {
      // No connectivity round-trip on web; the catalogue race is the wait.
      final q = _webQuality(qualityOverride ?? settings.wifiQuality);
      // Service alternation (2.0.31, Apu Saiyaara): recovery passes
      // the service that just failed in [avoid] ('Web' = catalogue,
      // 'Byte web' = server proxy). The retry must go to the OTHER
      // service — before, avoid was ignored on web, so a dead
      // catalogue link was retried until "Couldn't play" and the
      // proxy was never tried (and vice versa).
      final catalogueFailed = avoid.contains('Web');
      final proxyFailed = avoid.contains('Byte web');
      final order = (catalogueFailed && !proxyFailed)
          ? const ['proxy']
          : (proxyFailed && !catalogueFailed)
              ? const ['catalogue']
              : const ['catalogue', 'proxy', 'catalogue'];
      for (final service in order) {
        if (service == 'catalogue') {
          final direct = await _catalogueSource(it, q);
          if (direct != null) return direct;
        } else {
          final id = it.kind == ItemKind.video
              ? await _officialAudioId(it.id)
              : it.id;
          final proxy = webPlayUrl!(id, q);
          _noteStream(
            it,
            AudioStream(
              itag: 0,
              url: proxy.toString(),
              mime: 'audio/mp4; codecs="mp4a.40.2"',
              bitrate: q == AudioQuality.low ? 96000 : 160000,
              durationMs:
                  it.durationSec == null ? null : it.durationSec! * 1000,
              expiresAt: DateTime.now().add(const Duration(hours: 6)),
              client: 'Byte web',
            ),
          );
          return AudioSource.uri(proxy);
        }
      }
      throw StateError('No playable source for ${it.title}');
    }
    // Android/Windows service alternation (2.0.31): a YouTube stream
    // just failed (recovery, avoid non-empty) and the catalogue has
    // not — try the catalogue before re-asking YouTube clients. And
    // if YouTube resolution itself throws, the catalogue is the
    // second service instead of "Couldn't play".
    if (avoid.isNotEmpty && !avoid.contains('Web')) {
      final direct = await _catalogueSource(
          it, qualityOverride ?? settings.wifiQuality);
      if (direct != null) return direct;
    }
    final AudioStream s;
    try {
      // A music video plays as sound only: from the song's official audio
      // track when YouTube Music has one (no intro/outro, no video data).
      final id = it.kind == ItemKind.video
          ? await _officialAudioId(it.id)
          : it.id;
      s = await resolver.resolve(
        id,
        qualityOverride ?? await _quality(),
        preferMp4: _needsMp4,
        probe: settings.verifyStreams,
        avoid: avoid,
      );
    } catch (_) {
      if (!avoid.contains('Web')) {
        final direct = await _catalogueSource(
            it, qualityOverride ?? settings.wifiQuality);
        if (direct != null) return direct;
      }
      // Offline or blocked: the downloaded copy still plays.
      if (hasDl) {
        _gains[it.id] ??= _unknownGain;
        return AudioSource.uri(Uri.file(dl.path));
      }
      rethrow;
    }
    _noteStream(it, s);
    final an = _automixOn ? automix!.analysisOf(it.id) : null;
    _gains[it.id] = _normalizeNow
        ? (an != null
              ? loudnessGain(an.loudnessDb)
              : normalisationGain(s.loudnessDb))
        : 1.0;
    // Each client's stream must be fetched with that client's own user agent:
    // a fallback client's link played with another client's agent gets
    // refused partway through the song.
    if (chunkedStreams && s.contentLength != null && s.contentLength! > 0) {
      return ChunkedHttpSource(
        Uri.parse(s.url),
        length: s.contentLength!,
        mime: s.mime,
        userAgent: s.userAgent,
      );
    }
    return AudioSource.uri(
      Uri.parse(s.url),
      headers: s.userAgent == null ? null : {'User-Agent': s.userAgent!},
    );
  }

  final Map<String, String> _officialAudio = {};
  final Map<String, Item> _officialAudioItem = {};

  /// The official audio track of a music video (its own id when it has none).
  Future<String> _officialAudioId(String videoId) async {
    final known = _officialAudio[videoId];
    if (known != null) return known;
    var id = videoId;
    try {
      final v = await yt.versions(videoId).timeout(const Duration(seconds: 3));
      final audio = v?.audio?.item;
      if (audio != null) {
        id = audio.id;
        _officialAudioItem[videoId] = audio;
      }
    } catch (_) {}
    _officialAudio[videoId] = id;
    return id;
  }

  /// The canonical audio version of [it] — what actually plays for a music
  /// video (no intro/outro), with ITS duration. Lyrics use this so timings
  /// are picked for the audio cut, not the video cut (2.0.14). Null when
  /// [it] is not a video with a separate audio track.
  Future<Item?> canonicalAudioItem(Item it) async {
    if (it.kind != ItemKind.video || it.isLocal) return null;
    final known = _officialAudioItem[it.id];
    if (known != null) return known;
    await _officialAudioId(it.id);
    return _officialAudioItem[it.id];
  }

  /// Gain for a song whose loudness is unknown: reference level when
  /// normalizing (so it sits with normalized songs), full otherwise.
  double get _unknownGain => _normalizeNow ? normalisationGain(null) : 1.0;

  /// Web loudness gains learned this session, by song id.
  final Map<String, double> _webGainCache = {};
  final Set<String> _webGainBusy = {};

  /// Fetches [it]'s loudness figure in the background and, when it lands,
  /// corrects the gain (and the playing deck, if [it] is current). The
  /// catalogue audio itself has no loudness metadata; YouTube's player
  /// response for the canonical audio track does.
  void kickLoudness(Item it) {
    if (!_normalizeNow || it.isLocal || it.isAddon || it.isSmb || it.isDav) {
      return;
    }
    if (_webGainCache.containsKey(it.id) || !_webGainBusy.add(it.id)) return;
    unawaited(() async {
      try {
        final id = it.kind == ItemKind.video
            ? await _officialAudioId(it.id)
            : it.id;
        final p = await yt.player(id).timeout(const Duration(seconds: 6));
        final stream = pickAudioStream(p, AudioQuality.normal, preferMp4: true);
        final db = stream?.loudnessDb;
        if (db == null) return;
        final gain = normalisationGain(db);
        _webGainCache[it.id] = gain;
        if (_webGainCache.length > 300) {
          _webGainCache.remove(_webGainCache.keys.first);
        }
        _gains[it.id] = gain;
        if (current.value?.id == it.id && !loading.value) _applyVolumes();
      } catch (_) {
        // No loudness figure: reference gain stays; next play retries.
      } finally {
        _webGainBusy.remove(it.id);
      }
    }());
  }

  /// Test hook: the gain currently stored for [id].
  double? gainForTest(String id) => _gains[id];

  /// Fetch YouTube streams in bounded pieces (see [ChunkedHttpSource]).
  /// Off in the widget tests, whose fake player reads the link directly.
  bool chunkedStreams =
      !kIsWeb && !Platform.environment.containsKey('FLUTTER_TEST');

  final Map<String, double> _gains = {};
  double _gainFor(Item? it) =>
      ((it == null ? 1 : (_gains[it.id] ?? _unknownGain)) * _duck * _appVolume)
          .clamp(0.0, 1.0)
          .toDouble();

  /// The player's own volume (where the phone's media volume can't be set).
  double _appVolume = 1;
  double get appVolume => _appVolume;
  void setAppVolume(double v) {
    if (remote != null) {
      // Connect/Cast: volume active device ki badlegi, yaha ki nahi.
      _appVolume = v.clamp(0.0, 1.0);
      unawaited(remote!.remoteVolume(_appVolume));
      return;
    }
    _appVolume = v.clamp(0.0, 1.0);
    _applyVolumes();
  }

  /// Loads [src] on deck [p] and remembers which file it is.
  Future<void> _load(
    AudioPlayer p,
    AudioSource src, {
    Duration? initialPosition,
    bool preload = true,
  }) async {
    _deckFile.remove(p);
    if (src is UriAudioSource && src.uri.scheme == 'file')
      _deckFile[p] = src.uri.toFilePath();
    await p.setAudioSource(
      src,
      initialPosition: initialPosition,
      preload: preload,
    );
  }

  /// _load with the load deadline: on timeout the wedged deck is
  /// replaced before the error reaches recovery, so the retry loads
  /// on a fresh player/element instead of queueing behind the hang.
  Future<void> _loadTimed(
    AudioPlayer p,
    AudioSource src, {
    Duration? initialPosition,
    int? token,
  }) async {
    final loadToken = token ?? _loadToken;
    // Manual race, not Future.timeout: a wedged platform load can
    // keep its future in a zone where timeout never fires (seen in
    // the hang test: 400ms deadline, 8s, nothing). A plain Timer
    // always fires.
    final done = Completer<void>();
    final timer = Timer(loadTimeout, () {
      if (!done.isCompleted) {
        done.completeError(TimeoutException('load timed out', loadTimeout));
      }
    });
    unawaited(
      _load(p, src, initialPosition: initialPosition).then(
        (_) {
          if (!done.isCompleted) done.complete();
        },
        onError: (Object e, StackTrace st) {
          if (!done.isCompleted) done.completeError(e, st);
        },
      ),
    );
    try {
      await done.future;
    } on TimeoutException {
      // Token guard (2.0.30): gaana A hang, user B tap — A ka timer
      // fire hone par B ka deck dispose nahi hoga. Sirf current load
      // ka timeout hi deck badalta hai; stale load chup-chaap error
      // deta hai aur caller token check par ruk jata hai.
      if (loadToken == _loadToken && identical(p, _cur)) _replaceCurDeck();
      rethrow;
    } finally {
      timer.cancel();
    }
  }

  // ── ducking (the DJ talking over the music) ───────────────────────────
  double _duck = 1;
  Timer? _duckTimer;
  double get duckLevel => _duck;

  /// Lowers (or restores, with 1.0) the music volume smoothly over [ms].
  Future<void> duck(double level, {int ms = 450}) async {
    _duckTimer?.cancel();
    final from = _duck, to = level.clamp(0.0, 1.0);
    if (ms <= 0 || from == to) {
      _duck = to;
      _applyVolumes();
      return;
    }
    final started = DateTime.now().millisecondsSinceEpoch;
    final done = Completer<void>();
    _duckTimer = Timer.periodic(const Duration(milliseconds: 40), (t) {
      final k = ((DateTime.now().millisecondsSinceEpoch - started) / ms).clamp(
        0.0,
        1.0,
      );
      _duck = from + (to - from) * k;
      _applyVolumes();
      if (k >= 1) {
        t.cancel();
        if (!done.isCompleted) done.complete();
      }
    });
    return done.future.timeout(
      Duration(milliseconds: ms + 500),
      onTimeout: () {},
    );
  }

  void _applyVolumes() {
    if (_fading) return; // the fade tick applies it
    final (mode, at) = sleep.value;
    var v = _gainFor(current.value);
    if (mode == SleepMode.timer && at != null)
      v *= sleepFadeVolume(at.difference(DateTime.now()).inMilliseconds);
    _cur.setVolume(v);
  }

  bool get _automixOn => automix != null && settings.automix && !kIsWeb && !webLockMode;

  /// Is a blend between two songs running right now?
  bool get inTransition => _fading;

  /// The blend now running (or about to), for the player screen.
  TransitionPlan? get activePlan => _activePlan;

  // ── public API used by the UI ─────────────────────────────────────────
  /// Plays [items] starting at [start]. With [radio], the queue keeps
  /// filling with similar songs (like tapping a song in YouTube Music).
  /// Where the queue came from ("Kesariya Radio", an album or playlist name),
  /// shown on the player under the title.
  final ValueNotifier<String?> playingFrom = ValueNotifier(null);

  Future<void> playItems(
    List<Item> items, {
    int start = 0,
    bool? shuffle,
    bool radio = false,
    bool rememberShuffle = true,
    String? from,
    bool startPaused = false,
  }) async {
    // iOS: unlock the element NOW, synchronously in the tap gesture,
    // before the async catalogue resolve eats the gesture (2.0.32).
    if (kIsWeb || webLockMode) MediaSessionBridge.unlockAudio();
    final playable = items.where((i) => i.isPlayable).toList();
    if (playable.isEmpty) return;
    // Remap start through the playable filter: callers pass an index
    // into the unfiltered list.
    var s = 0;
    if (start > 0) {
      final wanted = items[start.clamp(0, items.length - 1)];
      final at = playable.indexWhere((i) => i.id == wanted.id);
      s = at >= 0
          ? at
          : items
                .take(start.clamp(0, items.length))
                .where((i) => i.isPlayable)
                .length
                .clamp(0, playable.length - 1);
    }
    playingFrom.value =
        from ??
        (radio
            ? '${playable[s].artists.isNotEmpty ? playable[s].artists.first.name : playable[s].title} Radio'
            : null);
    _cancelFade(finishIncoming: false);
    queueModel.load(playable, start: s, shuffle: shuffle);
    _preparedOnIdle = null;
    if (shuffle != null && rememberShuffle)
      unawaited(library.put('shuffle', shuffle));
    _queueChanged();
    await _playCurrent(startPaused: startPaused);
    if (radio && !playable[s].isLocal) {
      _radioFails = 0;
      _radioRetryAt = 0;
      unawaited(_extendWithRadio(playable[s], force: true));
    } else {
      topUpRadio();
    }
  }

  Future<void> playSong(Item it) => playItems([it], radio: true);

  /// 1.4.1: up next made from the listener's own signals (see dj/up_next.dart);
  /// null = YouTube Music's radio as it comes.
  Future<List<Item>> Function(Item seed, Set<String> exclude)? personalRadio;

  // ── 1.4.5 up next: with autoplay on, the queue always holds the next
  // [radioAhead] similar songs, filled as soon as a song starts (not in its
  // last 30 s) and topped up as they play; a failed fetch retries with a
  // back-off. A party guest never picks: it shows the host's list. ──

  /// Similar songs autoplay keeps ahead in the queue.
  static int radioAhead = 10;

  /// One fetch never holds the queue longer than this (a hung request used
  /// to leave autoplay stuck for the rest of the session).
  static Duration radioTimeout = const Duration(seconds: 20);

  /// Fetching similar songs right now (the queue shows a loading row).
  final ValueNotifier<bool> radioLoading = ValueNotifier(false);

  /// In a party as a guest: the host's upcoming songs (empty = not here
  /// yet). null = not a guest. A guest's own queue never picks a song.
  final ValueNotifier<List<Item>?> partyUpNext = ValueNotifier(null);

  /// A song the listener skipped by hand, and how much of it they heard
  /// (up next learns from it).
  void Function(Item it, int heardMs)? onUserSkip;

  /// Something else keeps the queue filled right now (the DJ's set).
  bool Function()? holdRadio;

  final Set<String> _radioIds = {};
  int _radioRetryAt = 0;
  int _radioFails = 0;

  /// Was [id] put in the queue by autoplay?
  bool isRadioPick(String id) => _radioIds.contains(id);

  /// Songs after the current one in the queue.
  int get upcomingCount =>
      max(0, queueModel.playOrder.length - queueModel.position - 1);

  /// Autoplay should keep the queue filled here.
  bool get radioWanted {
    final cur = current.value;
    return settings.autoplay &&
        cur != null &&
        !cur.isLocal &&
        remote == null &&
        partyUpNext.value == null &&
        queueModel.repeat == q.RepeatMode.off &&
        !(holdRadio?.call() ?? false);
  }

  /// Fills the queue up to [radioAhead] similar songs when it runs short.
  void topUpRadio() {
    if (!radioWanted || _extendingRadio || upcomingCount >= radioAhead) return;
    if (DateTime.now().millisecondsSinceEpoch < _radioRetryAt) return;
    unawaited(_extendWithRadio(current.value!));
  }

  /// A song skipped by hand within 30 s: the similar songs autoplay lined up
  /// by the same artist go (they're found again later if loved), then refill.
  void dropRadioLike(Item skipped) {
    final a = skipped.artists.isEmpty
        ? ''
        : skipped.artists.first.name.trim().toLowerCase();
    if (a.isEmpty) return;
    final order = queueModel.playOrder;
    // 1.4.5 QA: the song Next is about to play stays (this runs before the
    // queue moves), and an artist radio (nearly every song next by the same
    // artist) is not emptied: the ranker already sinks the artist for later
    // picks. Before, Next on "Arijit Singh Radio" wiped the list and stalled.
    final pos = queueModel.position;
    final drop = <int>[
      for (var i = order.length - 1; i > pos + 1; i--)
        if (_radioIds.contains(order[i].id) &&
            order[i].artists.any((x) => x.name.trim().toLowerCase() == a))
          i,
    ];
    final upcoming = order.length - pos - 1;
    if (upcoming - drop.length < 3) return;
    var changed = false;
    for (final i in drop) {
      queueModel.removeAt(i);
      changed = true;
    }
    if (changed) {
      _preparedOnIdle = null;
      _queueChanged();
    }
  }

  Future<void>? _radioJob;

  Future<void> _extendWithRadio(Item seed, {bool force = false}) async {
    if (partyUpNext.value != null) return;
    if (_extendingRadio) {
      // the listener is waiting (Next, a song's end): let the fetch running now land
      if (force) await _radioJob;
      return;
    }
    if (!force && DateTime.now().millisecondsSinceEpoch < _radioRetryAt) return;
    final job = Completer<void>();
    _radioJob = job.future;
    _extendingRadio = true;
    radioLoading.value = true;
    var added = 0;
    var stale = false;
    try {
      final noRepeat = settings.noRepeatInSession;
      List<Item> got = const [];
      if (personalRadio != null) {
        try {
          got = await personalRadio!(seed, {
            ...queueModel.originalOrder.map((i) => i.id),
            if (noRepeat) ...sessionSeen,
          }).timeout(radioTimeout);
        } catch (_) {}
      }
      if (got.isEmpty)
        got = (await yt.next(seed.id).timeout(radioTimeout)).queue;
      // "Don't repeat songs in this session": skip anything already played or suggested.
      final add = <Item>[];
      for (final i in got) {
        if (i.id == seed.id ||
            sameRecording(i, seed) ||
            queueModel.playOrder.any((x) => sameRecording(x, i)) ||
            !i.isPlayable ||
            queueModel.contains(i.id) ||
            (noRepeat && sessionSeen.contains(i.id)) ||
            add.any((x) => x.id == i.id))
          continue;
        add.add(i);
      }
      // the song changed while this was fetched: the picks were for another song
      if (current.value?.id != seed.id && !force) {
        stale = true;
        return;
      }
      sessionSeen.addAll(add.map((i) => i.id));
      _radioIds.addAll(add.map((i) => i.id));
      queueModel.addAll(add);
      added = add.length;
      if (add.isNotEmpty) {
        _queueChanged();
        _preparedOnIdle = null;
      }
    } catch (_) {
    } finally {
      _extendingRadio = false;
      radioLoading.value = false;
      job.complete();
      final now = DateTime.now().millisecondsSinceEpoch;
      if (stale) {
        _radioRetryAt = 0;
      } else if (added > 0) {
        _radioFails = 0;
        _radioRetryAt = now + 2000;
      } else {
        // nothing new (offline, a failed fetch): try again in 3, 6, 12 … 60 s
        _radioFails++;
        _radioRetryAt = now + min(60000, 3000 * (1 << min(_radioFails - 1, 5)));
      }
    }
  }

  void playNextItem(Item it) {
    if (queueModel.isEmpty) {
      playItems([it]);
      return;
    }
    queueModel.playNext(it);
    _preparedOnIdle = null;
    _queueChanged();
  }

  void addToQueue(Iterable<Item> its) {
    if (queueModel.isEmpty) {
      playItems(its.toList());
      return;
    }
    queueModel.addAll(its.where((i) => i.isPlayable));
    _preparedOnIdle = null;
    _queueChanged();
  }

  /// Everything after the current song is replaced by [its] (DJ "Switch it up").
  void replaceUpcoming(List<Item> its) {
    queueModel.clearUpcoming();
    queueModel.addAll(its.where((i) => i.isPlayable));
    _preparedOnIdle = null;
    _queueChanged();
  }

  /// Moves on to the next song with a quick blend (instead of a hard cut).
  Future<void> blendToNext({int ms = 3000}) async {
    if (webLockMode) return skipToNext(); // no blend deck on web
    final next = queueModel.nextItem;
    // A duplicate of the current song next in queue is not a blend
    // target: skipToNext steps past it to the distinct song.
    if (next == null ||
        (current.value != null && sameRecording(next, current.value!)) ||
        !_cur.playing ||
        _fading) {
      await skipToNext();
      return;
    }
    final from = automix?.analysisOf(next.id)?.audioStartMs ?? 0;
    if (_preparedOnIdle?.id != next.id) await _prepareNext(next, from: from);
    if (_preparedOnIdle?.id != next.id ||
        queueModel.nextItem?.id != next.id ||
        _fading) {
      await skipToNext();
      return;
    }
    final a = automix?.analysisOf(next.id);
    final plan = TransitionPlan(
      startAtMs: _cur.position.inMilliseconds,
      incomingFromMs: from,
      fadeMs: ms,
      inGain: a != null && _normalizeNow
          ? loudnessGain(a.loudnessDb)
          : (_gains[next.id] ?? 1),
      kind: 'simple',
    );
    await _startTransition(plan, ms);
  }

  void moveQueueItem(int from, int to) {
    queueModel.move(from, to);
    _preparedOnIdle = null;
    _queueChanged();
  }

  void removeFromQueue(int index) {
    if (index == queueModel.position) return; // can't remove what's playing
    queueModel.removeAt(index);
    _preparedOnIdle = null;
    _queueChanged();
  }

  void _queueChanged() {
    queue.add(queueModel.playOrder.map(mediaItemFor).toList());
    queueVersion.value++;
    _broadcast(_cur);
  }

  @override
  Future<void> play() async {
    if (kIsWeb || webLockMode) MediaSessionBridge.unlockAudio();
    if (current.value == null) return;
    _wantPlaying = true;
    _userStopped = false;
    _pushMediaSession(force: true); // lock screen: playing, at once
    if (remote != null) return remote!.remotePlay();
    // Play while a tapped song is still fetching: it starts the moment it
    // is ready — never resume the old song sitting in the deck (2.0.4 QA).
    if (loading.value && !(_gapToken == _loadToken)) {
      if (_heldLoadToken == _loadToken) {
        _heldLoadToken = -1;
        _broadcast(_cur);
      }
      return;
    }
    _heldLoadToken = -1;
    // Play during the pause between songs: start the next one now.
    if (_gapToken >= 0 && _gapToken == _loadToken) {
      if (_gapLoaded) {
        _clearGap();
        await _cur.play();
      } else {
        // still loading: it starts the moment it's ready
        _gapT?.cancel();
        _gapT = null;
        _gapHeld = false;
        waitingForNext.value = false;
        _broadcast(_cur);
      }
      return;
    }
    // Long pauses outlive YouTube's stream links: reload at the same spot.
    final s = currentStream.value;
    if (s != null &&
        s.expired &&
        !current.value!.isLocal &&
        !library.isDownloaded(current.value!.id)) {
      final pos = _cur.position;
      resolver.forget(current.value!.id);
      await _playCurrent(startAt: pos);
      return;
    }
    if (_cur.processingState == ProcessingState.idle) {
      await _playCurrent(
        startAt: _restoredAt ?? _cur.position,
      ); // 1.4.5: restored last song resumes at its spot
      return;
    }
    final fade = pauseFadeMs();
    if (fade > 0 && !_cur.playing) {
      // Fade in instead of starting at full volume.
      _duck = 0;
      _applyVolumes();
      unawaited(_cur.play());
      await duck(1, ms: fade);
      return;
    }
    await _cur.play();
  }

  @override
  Future<void> pause() async {
    _wantPlaying = false;
    _pushMediaSession(force: true); // lock screen: paused, at once
    if (remote != null) return remote!.remotePause();
    if (_holdGap()) return;
    // Pause while a tapped song is still fetching: it loads paused
    // instead of starting anyway (2.0.4 QA).
    if (loading.value) {
      _heldLoadToken = _loadToken;
      unawaited(_cur.pause().then((_) {}, onError: (_) {}));
      _broadcast(_cur);
      return;
    }
    _cancelFade(finishIncoming: true);
    final fade = pauseFadeMs();
    if (fade > 0 && _cur.playing) {
      await duck(0, ms: fade);
      await _deckCmd(_cur.pause());
      _duck = 1;
      _applyVolumes();
      return;
    }
    await _deckCmd(_cur.pause());
  }

  @override
  Future<void> stop() async {
    _wantPlaying = false;
    _userStopped =
        true; // 1.4.5: only Stop (or a swipe) takes the notification away
    _pushMediaSession(force: true);
    _loadToken++; // cancel any in-flight recovery/skip: Stop means stop (2.0)
    _deckToken = -1;
    _deckReady = false;
    loading.value =
        false; // 2.0.4 QA: Stop during a fetch left "loading" stuck on
    _heldLoadToken = -1;
    clock.set(clock.nowMs, playing: false);
    _restoredAt = null;
    _clearGap();
    _cancelFade(finishIncoming: false);
    // A backend that never reports idle (slow Windows mpv, web) must not
    // hang Stop — or the lock-screen controls — forever.
    await _deckCmd(_cur.stop());
    if (!identical(_idle, _cur)) await _deckCmd(_idle.stop());
    _preparedOnIdle = null;
    await super.stop();
  }

  @override
  Future<void> seek(Duration position) async {
    final dur = duration;
    if (position < Duration.zero) position = Duration.zero;
    if (dur != null && position > dur - const Duration(milliseconds: 250)) {
      position = dur > const Duration(milliseconds: 250)
          ? dur - const Duration(milliseconds: 250)
          : Duration.zero;
    }
    if (remote != null) {
      clock.set(position.inMilliseconds, hard: true);
      return remote!.remoteSeek(position);
    }
    _cancelFade(finishIncoming: true);
    if (_restoredAt != null && _cur.processingState == ProcessingState.idle) {
      _restoredAt =
          position; // 1.4.5: restored, not loaded yet: remember the spot
      clock.set(position.inMilliseconds, hard: true);
      _broadcast(_cur);
      return;
    }
    // Seeking in the next song during the pause between songs starts it there.
    final startNow = inGap && _gapLoaded;
    if (startNow) _clearGap();
    await _cur.seek(position);
    clock.set(position.inMilliseconds, hard: true);
    if (startNow) unawaited(_cur.play());
    seeks.value++; // party sync: a real seek (not a position glitch)
  }

  /// Same recording under another id/title variant? Radio and search
  /// queues routinely carry the song just heard again as the official
  /// audio, the video, or a "(From Movie)" entry — different id, same
  /// clean title + artist, near-identical duration. Id-dedupe passed
  /// it and the first song replayed as the "second" (Apu iPhone,
  /// 2.0.20). A version word on only one side (live/remix/lofi/cover)
  /// means a genuinely different take: not the same recording.
  static bool sameRecording(Item a, Item b) {
    if (a.id == b.id) return true;
    String norm(String t) => t
        .toLowerCase()
        .replaceAll('&quot;', '"')
        .replaceAll('&amp;', '&')
        .replaceAll(RegExp(r'\[[^\]]*\]'), ' ')
        .replaceAll(RegExp(r'\([^)]*\)'), ' ')
        .split('|')
        .first
        .replaceAll(RegExp(r'\b(feat|ft)\.?\b.*'), '')
        .replaceAll(
          RegExp(
            r'\b(official|full song|full video|music video|video song|lyrical|lyrics|audio song|visualizer|hd|4k|8k|with lyrics|from)\b',
          ),
          ' ',
        )
        .replaceAll(RegExp(r'[^a-z0-9 ]'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    final ta = norm(a.title), tb = norm(b.title);
    if (ta.isEmpty || ta != tb) return false;
    const versions = ['live', 'remix', 'lofi', 'cover', 'unplugged', 'karaoke', 'reprise', 'slowed', 'instrumental'];
    final ra = a.title.toLowerCase(), rb = b.title.toLowerCase();
    for (final v in versions) {
      if (ra.contains(v) != rb.contains(v)) return false;
    }
    String artist(Item i) =>
        i.artists.isEmpty ? '' : norm(i.artists.first.name.replaceAll(RegExp(r'\s*-\s*topic$'), ''));
    final aa = artist(a), ab = artist(b);
    final artistSame =
        aa.isEmpty || ab.isEmpty || aa == ab || aa.contains(ab) || ab.contains(aa);
    if (!artistSame) return false;
    final da = a.durationSec, db = b.durationSec;
    if (da != null && db != null && (da - db).abs() > 12) return false;
    return true;
  }

  /// Moves the queue to the next DISTINCT song. A duplicate of the song
  /// just heard sitting next in the queue (playlist with the song twice,
  /// radio refill, play-next of the same song) must not restart it:
  /// auto-advance and Next both have to land on the second song, not
  /// replay the first (Apu, 18 Dec). Repeat-one auto-advance is the one
  /// intended same-song case and is handled before this is called.
  /// Returns false only when there is nowhere to move to.
  bool _advanceQueue({bool userInitiated = false}) {
    final from = queueModel.current;
    if (!queueModel.next(userInitiated: userInitiated)) return false;
    if (from == null) return true;
    if (!userInitiated && queueModel.repeat == q.RepeatMode.one)
      return true; // repeat-one: same song again, on purpose
    if (!queueModel.playOrder.any((i) => !sameRecording(i, from)))
      return true; // queue is only this song: nothing distinct to land on
    var guard = 0;
    while (queueModel.current != null &&
        sameRecording(queueModel.current!, from) &&
        guard++ < queueModel.length) {
      if (!queueModel.next(userInitiated: true)) break;
    }
    return true;
  }

  @override
  Future<void> skipToNext() async {
    _cancelFade(finishIncoming: true);
    final skipped = current.value;
    if (skipped != null && remote == null)
      onUserSkip?.call(skipped, inGap ? 1 << 30 : _cur.position.inMilliseconds);
    if (_advanceQueue(userInitiated: true)) {
      await _playCurrent();
    } else if (partyUpNext.value?.isNotEmpty ?? false) {
      // a party guest: Next goes to the host's next song
      await playItems([partyUpNext.value!.first]);
    } else if (settings.autoplay && current.value != null) {
      await _extendWithRadio(current.value!, force: true);
      if (_advanceQueue(userInitiated: true)) await _playCurrent();
    }
  }

  @override
  Future<void> skipToPrevious() async {
    _cancelFade(finishIncoming: true);
    // During the pause between songs the next one sits at 0:00: back goes to
    // the song that just ended.
    if ((!inGap && _cur.position > const Duration(seconds: 3)) ||
        !queueModel.previous()) {
      await seek(Duration.zero);
      return;
    }
    await _playCurrent();
  }

  @override
  Future<void> skipToQueueItem(int index) async {
    if (index < 0 || index >= queueModel.length) return;
    _cancelFade(finishIncoming: false);
    queueModel.jumpTo(index);
    await _playCurrent();
  }

  @override
  Future<void> setShuffleMode(AudioServiceShuffleMode shuffleMode) async {
    queueModel.setShuffle(shuffleMode != AudioServiceShuffleMode.none);
    await library.put('shuffle', queueModel.shuffle);
    _preparedOnIdle = null;
    _queueChanged();
  }

  @override
  Future<void> setRepeatMode(AudioServiceRepeatMode repeatMode) async {
    queueModel.repeat = switch (repeatMode) {
      AudioServiceRepeatMode.none => q.RepeatMode.off,
      AudioServiceRepeatMode.one => q.RepeatMode.one,
      _ => q.RepeatMode.all,
    };
    await library.put('repeat', queueModel.repeat.index);
    _preparedOnIdle = null;
    _broadcast(_cur);
  }

  Future<void> cycleRepeat() => setRepeatMode(switch (queueModel.repeat) {
    q.RepeatMode.off => AudioServiceRepeatMode.all,
    q.RepeatMode.all => AudioServiceRepeatMode.one,
    q.RepeatMode.one => AudioServiceRepeatMode.none,
  });

  @override
  Future<void> setSpeed(double speed) async {
    final s = speed.clamp(0.5, 2.0);
    settings.speed = s;
    _ease = null;
    await _cur.setSpeed(s);
    if (!identical(_idle, _cur)) await _idle.setSpeed(s);
    clock.set(position.inMilliseconds, speed: s, hard: true);
    // just_audio fires its playback event BEFORE updating speed, so a
    // broadcast from that event still carries the old speed; while paused
    // nothing else broadcasts, leaving the lock-screen bar at the old rate
    // (Windows CI). Publish the final state ourselves.
    _broadcast(_cur);
  }

  Future<void> applySkipSilence() async {
    for (final p in [_cur, _idle]) {
      try {
        await p.setSkipSilenceEnabled(settings.skipSilence);
      } catch (_) {}
    }
  }

  // ── sleep timer ───────────────────────────────────────────────────────
  void setSleepTimer(Duration? d) {
    if (d == null) {
      sleep.value = (SleepMode.off, null);
      _cur.setVolume(_gainFor(current.value));
    } else {
      sleep.value = (SleepMode.timer, DateTime.now().add(d));
    }
  }

  void sleepAtEndOfTrack() => sleep.value = (SleepMode.endOfTrack, null);

  // ── casting ───────────────────────────────────────────────────────────
  /// The phone goes quiet while a Cast device plays.
  Future<void> pauseLocalForRemote() async {
    _cancelFade(finishIncoming: false);
    await _cur.pause();
    if (!identical(_idle, _cur)) await _idle.stop();
    _preparedOnIdle = null;
    _remoteTick?.cancel();
    _remoteTick = Timer.periodic(
      const Duration(seconds: 1),
      (_) => remoteChanged(),
    );
  }

  /// Casting ended: carry on here from [at].
  Future<void> resumeLocalAfterRemote(Duration at, {bool play = true}) async {
    _remoteTick?.cancel();
    _remoteTick = null;
    await _playCurrent(startAt: at);
    if (!play) await _cur.pause();
    _broadcast(_cur);
  }

  /// The remote's state moved: refresh the clock, buttons and lock screen.
  void remoteChanged() {
    final r = remote;
    if (r == null) return;
    clock.set(r.positionMs, playing: r.remotePlaying);
    final st = playbackState.value;
    playbackState.add(
      st.copyWith(
        playing: r.remotePlaying,
        controls: [
          MediaControl.skipToPrevious,
          if (r.remotePlaying) MediaControl.pause else MediaControl.play,
          MediaControl.skipToNext,
        ],
        systemActions: lockScreenActions,
        androidCompactActionIndices: const [0, 1, 2],
        updatePosition: Duration(milliseconds: r.positionMs),
        bufferedPosition: Duration(milliseconds: r.positionMs),
        speed: 1.0,
        processingState: AudioProcessingState.ready,
      ),
    );
  }

  /// Connect controller view: active device par jo baj raha hai wahi
  /// yaha dikhao — bina yaha awaaz chalaye, bina remote ko echo bheje.
  void syncRemoteView(List<Item> items, int index, Duration position, {required bool playing}) {
    if (items.isEmpty || index < 0 || index >= items.length) return;
    queueModel.load(items, start: index);
    current.value = items[index];
    _publish(mediaItemFor(items[index]));
    _queueChanged();
    clock.set(position.inMilliseconds, playing: playing, hard: true);
    remoteChanged();
  }

  /// The song on the remote finished: next one, same rules as here.
  Future<void> remoteEnded() async {
    if (_advanceQueue()) {
      await _playCurrent();
    } else if (settings.autoplay && current.value != null) {
      await _extendWithRadio(current.value!, force: true);
      if (_advanceQueue()) await _playCurrent();
    }
    _queueChanged();
  }

  String? _artPath;

  /// Sends the song's details to the lock screen / notification, keeping
  /// its picture file safe from clean-up while it's on screen.
  void _publish(MediaItem m) {
    final u = m.artUri;
    if (u != null && u.isScheme('file')) {
      final path = u.toFilePath();
      if (path != _artPath) {
        LockArt.use(path, previous: _artPath);
        _artPath = path;
      }
    }
    mediaItem.add(m);
    _pushMediaSession(force: true);
  }

  /// Makes the sharp square picture for [it] when it isn't on the phone yet
  /// (or only a small stand-in is), then swaps it in if [it] still plays.
  void _publishArt(Item it) {
    final have = LockArt.existing(it);
    if (have != null && LockArt.isFull(have)) return;
    unawaited(
      LockArt.make(it).then((f) {
        final mi = mediaItem.value;
        if (f == null ||
            current.value?.id != it.id ||
            mi == null ||
            mi.id != it.id)
          return;
        final u = Uri.file(f.path);
        if (mi.artUri != u) _publish(mi.copyWith(artUri: u));
      }),
    );
  }

  // ── the core: start the current queue item ───────────────────────────
  Future<void> _playCurrent({
    Duration? startAt,
    Duration? afterGap,
    bool startPaused = false,
    bool autoAdvance = false,
  }) async {
    final it = queueModel.current;
    if (it == null) return;
    _restoredAt = null; // 1.4.5 (resume point)
    _userStopped = false;
    _wantPlaying = !startPaused;
    // Web lock screen: auto-advance (and lock-screen skips while hidden)
    // load onto the SAME deck/element that was just playing. Swapping to
    // the prepared idle deck means play() on an element iOS never unlocked,
    // which it refuses in the background — the song showed but never sounded.
    final sameDeck = webLockMode; // 2.0.22: web always the one element
    final token = ++_loadToken;
    _loadStartedMs = DateTime.now().millisecondsSinceEpoch;
    _autoAdvanceLoad = autoAdvance;
    _prepTries = 0;
    _tailFor = null;
    _tailTimer?.cancel();
    _tailTimer = null;
    if (afterGap != null || startPaused) {
      _beginGap(afterGap ?? Duration.zero, token, held: startPaused);
    } else {
      _clearGap();
    }
    _attempts = 0;
    _recovering = false;
    _failedClients.clear();
    _lastGoodId = it.id;
    _lastGoodPosition = startAt ?? Duration.zero;
    _healthyFromMs = startAt?.inMilliseconds ?? 0;
    _stallSince = null;
    error.value = null;
    _deckToken = -1; // deck still holds the previous song until loaded+ready
    _deckReady = false;
    loading.value = true; // instant feedback on tap (2.0.3)
    currentStream.value = null; // never show the previous song's stream
    // UI/lyrics switch to the new song NOW, so the old song must go
    // silent NOW too — not after automix/prepared checks/link fetch.
    // That window was Apu's 19:15 bug: Samjhawan title+lyrics, Binte
    // Dil still sounding. Pause (not stop) keeps the iOS-unlocked
    // element for the same-deck load that follows.
    // Remember the file sounding now, then silence it SYNCHRONOUSLY
    // (JS el.pause()) and await Dart pause BEFORE the UI/lyrics
    // switch: async pause alone landed after the switch on iPhone
    // and the old song kept sounding (Apu 2.0.23).
    final prevSt = webLockMode ? webAudioState() : null;
    _prevWebSrcKey = (prevSt != null && prevSt.src.isNotEmpty)
        ? _webUrlKey(Uri.parse(prevSt.src))
        : (_expectedWebSrc != null
            ? _webUrlKey(Uri.parse(_expectedWebSrc!))
            : null);
    _setExpectedWebSrc(null);
    if (webLockMode) webSilenceAll();
    if (sameDeck) {
      try {
        await _cur.pause().timeout(const Duration(milliseconds: 800));
      } catch (_) {}
      if (token != _loadToken) return;
    }
    current.value = it;
    sessionSeen.add(it.id);
    if (it.isOnPhone)
      unawaited(
        AudioFormats.of(it.id.substring(6)),
      ); // the real format, for the badge
    _publish(mediaItemFor(it));
    _publishArt(it);
    clock.set(startAt?.inMilliseconds ?? 0, playing: false);
    _broadcast(_cur);
    if (settings.saveHistory) unawaited(library.addHistory(it));
    _prefetchCovers();
    _prefetchNextWeb(); // next links resolve while this song loads/plays
    if (remote != null) {
      try {
        await _cur.stop();
        await remote!.load(it, startAt: startAt);
      } catch (_) {
        // never leave loading stuck on (blocks advance/watchdog)
      } finally {
        if (token == _loadToken) loading.value = false;
      }
      return;
    }
    _automixKick(it);

    // Prepared on the other deck already → instant, gap-free start — unless
    // that link has gone stale (prepared hours ago, expired, or it broke).
    if (_preparedOnIdle?.id == it.id && startAt == null && _preparedIsStale()) {
      resolver.forget(it.id); // and don't hand back the same old link
      _preparedOnIdle = null;
    }
    if (!sameDeck && _preparedOnIdle?.id == it.id && startAt == null) {
      final old = _cur;
      _cur = _idle;
      _idle = old;
      _preparedOnIdle = null;
      // A throw here used to strand the song: metadata showing, loading
      // stuck true, no play/skip/watchdog. Deck is already loaded, so
      // stop/volume/speed failures must not block starting it.
      try {
        await old.stop();
      } catch (_) {}
      // 2.0.4 QA: a newer tap during these awaits owns the decks and the
      // loading flag now — this stale start must not clear its loading
      // (that unfroze the new song's clock on the old position).
      if (token != _loadToken) return;
      try {
        await _cur.setVolume(_gainFor(it));
      } catch (_) {}
      if (token != _loadToken) return;
      try {
        await _cur.setSpeed(settings.speed);
      } catch (_) {}
      if (token != _loadToken) return;
      currentStream.value = _preparedStream ?? _streamFor[it.id];
      _setExpectedWebSrc(currentStream.value?.url);
      _deckToken = token;
      _deckReady = _cur.processingState == ProcessingState.ready;
      clock.set(_idleFrom ?? 0, playing: false);
      _errorSkipStreak = 0; // a song loaded: skip chain broken
      _startLoaded(token);
      loading.value = false;
      _broadcast(_cur);
      _prefetchNextWeb();
      return;
    }
    try {
      // 2.0.3: the old song must stop the moment another is tapped, not
      // keep playing while the new one is fetched (Apu's bug, worst on
      // web where fetching takes seconds). Pause both decks now, without
      // awaiting them, and fetch in parallel.
      // Same-deck (auto-advance/lock): PAUSE the old song NOW, before
      // fetching the new link. It used to keep sounding under the new
      // title for the whole fetch — and forever if the load then
      // failed/retried (Apu 19:15). Pause, not stop: the element stays
      // the unlocked one iOS trusts for background play.
      if (sameDeck) {
        unawaited(_cur.pause().then((_) {}, onError: (_) {}));
      } else {
        unawaited(_cur.stop().then((_) {}, onError: (_) {}));
      }
      if (!identical(_idle, _cur))
        unawaited(_idle.stop().then((_) {}, onError: (_) {}));
      _preparedOnIdle = null;
      final src = await _sourceFor(it);
      if (token != _loadToken) return; // user moved on meanwhile
      if (src is UriAudioSource) _setExpectedWebSrc(src.uri.toString());
      await _loadTimed(_cur, src, initialPosition: startAt, token: token);
      if (token != _loadToken) return;
      // Verify the element really switched streams. If currentSrc is
      // still the previous song, reload once; still wrong = load error
      // (fresh-link retry), never play the old song under the new title.
      try {
        await _verifyWebSrcSwitched();
      } catch (_) {
        // Reload once on the silenced element, verify again; still
        // wrong = load error (fresh-link retry), old song silent.
        if (webLockMode) webSilenceAll();
        await _cur.pause();
        await _loadTimed(_cur, src, initialPosition: startAt, token: token);
        if (token != _loadToken) return;
        await _verifyWebSrcSwitched();
      }
      _deckToken = token;
      _deckReady = _cur.processingState == ProcessingState.ready;
      clock.set(
        startAt?.inMilliseconds ?? 0,
        playing: false,
      ); // new song starts at its own 0:00
      await _cur.setVolume(_gainFor(it));
      await _cur.setSpeed(settings.speed);
      _errorSkipStreak = 0; // a song loaded: skip chain broken
      _startLoaded(token);
      _prefetchNextWeb();
    } catch (e) {
      if (token != _loadToken) return;
      await _handleLoadError(it, e, startAt);
    } finally {
      if (token == _loadToken) {
        loading.value = false;
        _broadcast(_cur); // final state (playing/position/speed) once loaded
      }
    }
  }

  /// Web: resolve the next two queue songs' links while this one plays.
  void _prefetchNextWeb() {
    if (!webLockMode || webPrefetch == null) return;
    for (final n
        in queueModel.playOrder.skip(queueModel.position + 1).take(2)) {
      webPrefetch!(n, settings.wifiQuality);
      kickLoudness(n); // its sound level is ready when its turn comes
    }
  }

  int get _attemptCap => kIsWeb ? 3 : maxAttempts;

  /// Recovery attempts for the song that's playing (a fresh song starts at 0).
  int _attempts = 0;
  bool _recovering = false;

  /// This load came from a natural track end. If it fails: ONE retry,
  /// then stay on that song paused with the error showing — never
  /// skip on through the queue (Apu 2.0.24: sab skip ho jate ha).
  bool _autoAdvanceLoad = false;

  /// Consecutive error-driven skips with no song sounding in between.
  /// At most one: a second failure stays put instead of eating the
  /// queue. Reset whenever a song loads successfully.
  int _errorSkipStreak = 0;
  final Set<String> _failedClients = {};
  int _healthyFromMs = 0;

  // 2.0: last position the player reliably reported for the current song.
  // When a stream breaks, just_audio often reports position 0 — recovering
  // from that restarted the song from the beginning (Apu's bug). Recovery
  // now resumes from the furthest reliable spot instead.
  String? _lastGoodId;
  Duration _lastGoodPosition = Duration.zero;

  void _notePosition(Item? it, Duration pos) {
    if (it == null) return;
    if (_lastGoodId != it.id) {
      _lastGoodId = it.id;
      _lastGoodPosition = pos;
    } else if (pos > _lastGoodPosition) {
      _lastGoodPosition = pos;
    }
  }

  /// Where recovery should resume: never behind the last reliable spot.
  Duration _resumeAt(Item it, Duration? reported) {
    final r = reported ?? Duration.zero;
    if (_lastGoodId == it.id && _lastGoodPosition > r) return _lastGoodPosition;
    return r;
  }

  /// How many times a broken song is re-fetched before Byte moves on.
  int maxAttempts = 6; // web uses 3 (see _attemptCap): the same direct link retried 6 times only delays the skip

  /// The pause before each retry (tests shorten it).
  Duration Function(int attempt) retryBackoff = (n) => Duration(
    milliseconds: n <= 1 ? 0 : (n == 2 ? 800 : (n == 3 ? 2000 : 4000)),
  );

  /// "Couldn't play X, skipped" and similar one-off notes for the screen.
  final ValueNotifier<String?> notice = ValueNotifier(null);

  /// A song broke (failed to load, refused mid-song, stalled, or ended far
  /// too early): fetch a fresh link — from another client after the first
  /// try — and carry on from the same spot. Only when every try fails does
  /// Byte skip, and then it says so.
  Future<void> _handleLoadError(Item it, Object e, Duration? startAt) async {
    startAt = _resumeAt(it, startAt); // 2.0: never restart from 0 after a break
    if (_recovering) return; // the same failure is often reported twice
    _recovering = true;
    // Mid-song stall on web: two of them step the session cap down
    // (320->160->96), recovery below reloads at the same position.
    if ((kIsWeb || webLockMode) &&
        startAt != null &&
        startAt > const Duration(seconds: 5)) {
      if (++_webStalls >= 2) {
        _webStalls = 0;
        final cap = _webCap ?? AudioQuality.normal;
        if (cap.index > 0) _webCap = AudioQuality.values[cap.index - 1];
      }
    }
    final token = _loadToken;
    Object err = e;
    try {
      while (!it.isLocal &&
          !_loadCapExceeded &&
          _attempts < (_autoAdvanceLoad ? 1 : _attemptCap)) {
        _attempts++;
        if (_attempts > 1) {
          // A dropped connection: wait for it instead of burning the retries.
          if (_friendly(err) == 'No internet connection' || !await _online())
            break;
          await Future<void>.delayed(retryBackoff(_attempts));
        }
        if (token != _loadToken || current.value?.id != it.id) return;
        final failed = currentStream.value?.client;
        if (failed != null && failed.isNotEmpty) _failedClients.add(failed);
        resolver.forget(it.id);
        // Web: the cached direct link is what just failed — drop it so
        // this retry searches fresh (and can land on another quality /
        // version) instead of replaying the same dead link 3 times.
        await webInvalidate?.call(it.id); // catalogue is all-platform now
        try {
          // Fresh link every try, clients that already failed go last,
          // quality steps down as attempts mount (2.0: songs stopping
          // midway on Android must keep trying, not give up after 3).
          final src = await _sourceFor(
            it,
            // The client that just failed goes last from the FIRST
            // retry: re-asking it first re-picked the same dead
            // 50 kbps link (2.0.29). Quality steps down only to
            // normal on MP4 phones — "low" there IS itag 139.
            avoid: {..._failedClients},
            qualityOverride: _attempts >= 3 && (!_needsMp4 || webLockMode)
                ? AudioQuality.low
                : (_attempts >= 2 ? AudioQuality.normal : null),
          );
          if (token != _loadToken) return;
          if (!identical(_idle, _cur)) await _idle.stop();
          if (src is UriAudioSource) _setExpectedWebSrc(src.uri.toString());
          if (webLockMode) webSilenceAll();
          await _cur.pause();
          await _loadTimed(_cur, src, initialPosition: startAt, token: token);
          await _verifyWebSrcSwitched();
          if (token != _loadToken) return;
          _deckToken = token;
          _deckReady = _cur.processingState == ProcessingState.ready;
          clock.set(startAt.inMilliseconds, playing: false);
          await _cur.setVolume(_gainFor(it));
          await _cur.setSpeed(settings.speed);
          // Paused while it fetched (2.0.4 QA): recovered, but stays paused.
          if (_heldLoadToken == token) {
            _heldLoadToken = -1;
            clock.set(startAt.inMilliseconds, playing: false);
          } else {
            _playDeck(token);
          }
          _healthyFromMs = startAt.inMilliseconds;
          _errorSkipStreak = 0;
          error.value = null;
          _broadcast(_cur);
          return;
        } catch (e2) {
          err = e2;
          if (token != _loadToken) return;
        }
      }
      if (token != _loadToken) return;
      final msg = _friendly(err);
      if (msg == 'No internet connection' || !await _online()) {
        // The connection dropped: don't skip through the whole queue. Wait for
        // it to come back, then carry on from the same spot.
        error.value =
            'No internet connection — resumes when you\'re back online';
        _broadcast(_cur);
        final id = it.id;
        final at = startAt;
        _recovering = false;
        await waitOnline();
        if (current.value?.id == id &&
            token == _loadToken &&
            error.value != null) {
          error.value = null;
          final held =
              _heldLoadToken == token; // paused while waiting (2.0.4 QA)
          await _playCurrent(startAt: at, startPaused: held);
          if (!held && !_cur.playing) unawaited(_cur.play());
        }
        return;
      }
      error.value = msg;
      _broadcast(_cur);
      // A manually tapped broken song: move on once, and say so. But a
      // song reached by natural end (or a second failure in a row)
      // STAYS: paused on that song with the error showing. Skipping
      // on from there ate the whole queue (Apu 2.0.24 sab skip).
      final id = it.id;
      final maySkip = !_autoAdvanceLoad && _errorSkipStreak == 0;
      Future.delayed(const Duration(milliseconds: 1800), () {
        // Paused while it fetched: don't skip-and-play behind their back.
        if (current.value?.id == id &&
            token == _loadToken &&
            _heldLoadToken != token &&
            error.value != null) {
          if (maySkip && queueModel.peekNext(userInitiated: true) != null) {
            _errorSkipStreak++;
            notice.value = 'Couldn\'t play ${it.title}, skipped';
            skipToNext();
          } else {
            notice.value = 'Couldn\'t play ${it.title}';
            _wantPlaying = false;
            if (webLockMode) webSilenceAll();
            unawaited(_cur.pause().then((_) {}, onError: (_) {}));
            _pushMediaSession(force: true);
            _broadcast(_cur);
          }
        }
      });
    } finally {
      _recovering = false;
    }
  }

  String _friendly(Object e) {
    final s = '$e';
    if (s.contains('SocketException') ||
        s.contains('Failed host lookup') ||
        s.contains('Network'))
      return 'No internet connection';
    if (s.contains('not a bot') || s.contains('LOGIN_REQUIRED'))
      return 'The music server is asking you to sign in for this song';
    if (s.contains('unavailable') || s.contains('UNPLAYABLE'))
      return 'This song isn\'t available';
    return 'Couldn\'t play this song';
  }

  void _onPlayerError(AudioPlayer p, Object e) {
    if (p != _cur || loading.value || !_deckIsCurrent) return;
    final it = current.value;
    if (it == null) return;
    _handleLoadError(it, e, _resumeAt(it, _cur.position));
  }

  void _onPlayerState(AudioPlayer p, PlayerState s) {
    // 2.0.3: while a tapped song loads, the deck still holds the old one;
    // its state must not move the new song's clock (fake progress in the
    // video: 0:27→0:32 under "Loading stream…") or end the new track.
    // The deck token is the guard for that: it only matches once the deck
    // holds the current song. _deckReady must NOT gate completion — on
    // web/Windows the ready event can be coalesced (buffering → completed,
    // or the app backgrounded on the lock screen), and gating on it left
    // playback stopped at the end of a song instead of auto-advancing.
    if (p != _cur || _deckToken != _loadToken) return;
    if (s.processingState == ProcessingState.ready || s.playing)
      _deckReady = true;
    if (s.processingState == ProcessingState.completed &&
        !_fading &&
        !loading.value) {
      final it = current.value;
      if (it != null && _endedEarly(p)) {
        _handleLoadError(
          it,
          StateError('the stream ended early'),
          _resumeAt(it, p.position),
        );
      } else {
        _onTrackEnded();
      }
      return;
    }
    if (loading.value || !_deckIsCurrent) return;
    if (s.processingState == ProcessingState.ready)
      _notePosition(current.value, p.position);
    clock.set(
      p.position.inMilliseconds,
      playing: s.playing && s.processingState == ProcessingState.ready,
      speed: p.speed,
    );
  }

  /// The next two songs' covers, fetched while this one plays (list size and
  /// player size), so they show at once when their turn comes.
  void _prefetchCovers() {
    final order = queueModel.playOrder;
    final at = queueModel.position;
    for (var k = 1; k <= 2 && at + k < order.length; k++) {
      final t = order[at + k].thumb;
      for (final px in const [226, 1080]) {
        unawaited(CoverCache.prefetch(resizeThumb(t, px)));
      }
      unawaited(
        squareArtFor(order[at + k]),
      ); // lock-screen picture ready before its turn
    }
  }

  // ── Android Auto / car and watch browsing ─────────────────────────────
  static const _folders = {
    'recent': 'Recently played',
    'liked': 'Liked songs',
    'playlists': 'Playlists',
    'downloads': 'Downloads',
  };

  MediaItem _folder(String id, String title) =>
      MediaItem(id: id, title: title, playable: false);
  MediaItem _carItem(String folder, Item it) {
    final m = mediaItemFor(it);
    return m.copyWith(id: 'item:$folder:${it.id}', playable: true);
  }

  List<Item> _carList(String folder) {
    if (folder == 'recent') {
      final seen = <String>{};
      return [
        for (final h in library.history)
          if (seen.add(h.item.id)) h.item,
      ].take(50).toList();
    }
    if (folder == 'liked') return library.likes.take(200).toList();
    if (folder == 'downloads')
      return [for (final d in library.downloads) d.item];
    if (folder.startsWith('pl:'))
      return library.playlist(folder.substring(3))?.items ?? const [];
    return const [];
  }

  @override
  Future<List<MediaItem>> getChildren(
    String parentMediaId, [
    Map<String, dynamic>? options,
  ]) async {
    if (parentMediaId == AudioService.browsableRootId) {
      return [for (final e in _folders.entries) _folder(e.key, e.value)];
    }
    if (parentMediaId == AudioService.recentRootId) {
      return [
        for (final it in _carList('recent').take(10)) _carItem('recent', it),
      ];
    }
    if (parentMediaId == 'playlists') {
      return [
        for (final p in library.playlists)
          MediaItem(
            id: 'pl:${p.id}',
            title: p.name,
            playable: false,
            artUri: p.artwork == null
                ? null
                : Uri.tryParse(resizeThumb(p.artwork, 544) ?? ''),
          ),
      ];
    }
    return [
      for (final it in _carList(parentMediaId)) _carItem(parentMediaId, it),
    ];
  }

  @override
  Future<void> playFromMediaId(
    String mediaId, [
    Map<String, dynamic>? extras,
  ]) async {
    if (!mediaId.startsWith('item:')) return;
    final rest = mediaId.substring(5);
    final cut = rest.lastIndexOf(':');
    if (cut <= 0)
      return; // 1.4.5 QA: a malformed id from the car no longer throws
    final folder = rest.substring(0, cut), id = rest.substring(cut + 1);
    final list = _carList(folder);
    final at = list.indexWhere((i) => i.id == id);
    if (at < 0) return;
    await playItems(
      list,
      start: at,
      from: folder.startsWith('pl:')
          ? library.playlist(folder.substring(3))?.name
          : _folders[folder],
    );
  }

  @override
  Future<void> playFromSearch(
    String query, [
    Map<String, dynamic>? extras,
  ]) async {
    if (query.trim().isEmpty) {
      final recent = _carList('recent');
      if (recent.isNotEmpty) await playItems(recent);
      return;
    }
    try {
      final r = await yt.search(query, SearchFilter.songs);
      final songs = r.where((i) => i.isPlayable).toList();
      if (songs.isNotEmpty) await playItems([songs.first], radio: true);
    } catch (_) {}
  }

  // ── keeping a song alive ─────────────────────────────────────────────
  DateTime? _stallSince;
  int _watchPosMs = -1;
  DateTime? _watchPosAt;

  /// A link that doesn't start within this long is treated as broken.
  // A load that has not started in 10s on web is a dead link, not a
  // slow one: fail into recovery (next client) instead of spinning.
  Duration loadTimeout = const Duration(seconds: kIsWeb ? 10 : 25);

  /// Total cap resolve+load+recovery for one tap: gaana 60s loading
  /// par atka na rahe (2.0.30). Tests shorten.
  Duration loadTotalCap = const Duration(seconds: 35);
  int _loadStartedMs = 0;
  bool get _loadCapExceeded =>
      _loadStartedMs > 0 &&
      DateTime.now().millisecondsSinceEpoch - _loadStartedMs >
          loadTotalCap.inMilliseconds;

  /// How long the player may sit buffering mid-song before Byte fetches a fresh link.
  Duration stallTimeout = const Duration(seconds: 8);

  /// The song's real length as YouTube reports it (null when unknown).
  int? _expectedMs(Item it) {
    final s = currentStream.value;
    if (s?.durationMs != null &&
        s!.durationMs! > 0 &&
        it.id == current.value?.id)
      return s.durationMs;
    return it.durationSec != null && it.durationSec! > 0
        ? it.durationSec! * 1000
        : null;
  }

  void _watchdog(AudioPlayer p) {
    final it = current.value;
    if (it == null ||
        remote != null ||
        _fading ||
        _recovering ||
        it.isLocal ||
        it.isDav ||
        it.isAddon ||
        it.isSmb) {
      _stallSince = null;
      return;
    }
    final buffering =
        p.playing &&
        (p.processingState == ProcessingState.buffering ||
            p.processingState == ProcessingState.loading);
    // Frozen position while "ready" (a dead connection ExoPlayer hasn't
    // reported yet) counts as a stall too.
    final posMs = p.position.inMilliseconds;
    if (p.playing &&
        p.processingState == ProcessingState.ready &&
        posMs != _watchPosMs) {
      _watchPosMs = posMs;
      _watchPosAt = DateTime.now();
    }
    final frozen =
        !kIsWeb &&
        p.playing &&
        p.processingState == ProcessingState.ready &&
        _watchPosAt != null &&
        DateTime.now().difference(_watchPosAt!) > stallTimeout &&
        (_expectedMs(it) == null || posMs < _expectedMs(it)! - 5000);
    if ((!buffering && !frozen) || loading.value) {
      _stallSince = null;
    } else {
      _stallSince ??= DateTime.now();
      if (DateTime.now().difference(_stallSince!) > stallTimeout) {
        _stallSince = null;
        unawaited(
          _handleLoadError(
            it,
            StateError('stream stalled'),
            _resumeAt(it, p.position),
          ),
        );
        return;
      }
    }
    // A good stretch of playback earns the retries back.
    if (_attempts > 0 &&
        p.playing &&
        p.processingState == ProcessingState.ready &&
        p.position.inMilliseconds - _healthyFromMs > 10000) {
      _attempts = 0;
      _failedClients.clear();
    }
    // Buffer stable for a minute: next song may try 320 (2.0.32).
    if ((kIsWeb || webLockMode) &&
        p.playing &&
        p.processingState == ProcessingState.ready &&
        p.position.inMilliseconds - _healthyFromMs > 60000 &&
        _webCap == AudioQuality.normal) {
      _webCap = AudioQuality.high;
    }
  }

  /// "Completed" long before the end means the connection gave out.
  bool _endedEarly(AudioPlayer p) {
    final it = current.value;
    if (it == null || it.isLocal || remote != null || _attempts >= _attemptCap)
      return false;
    // 2.0.1 web fix: browsers report position 0 the moment a song ends, so
    // judge by the furthest spot actually reached. Without this every web
    // song looked "ended early", recovery reloaded it near its end, it
    // completed again, and the same song played over and over.
    var pos = p.position.inMilliseconds;
    if (_lastGoodId == it.id && _lastGoodPosition.inMilliseconds > pos)
      pos = _lastGoodPosition.inMilliseconds;
    final want = _expectedMs(it);
    final known = p.duration?.inMilliseconds ?? want;
    if (want == null || known == null) return false;
    // The web file can be a few seconds shorter than the YouTube length:
    // reaching the player's own duration is a natural end.
    if (p.duration != null && pos >= p.duration!.inMilliseconds - 2500)
      return false;
    return pos < known - 5000 && pos < want - 5000;
  }

  bool _ending = false;
  int _endedToken = -1; // load token whose end was already handled (tick backup must not re-fire at queue end)
  Future<void> _onTrackEnded() async {
    if (_ending) return;
    _ending = true;
    _endedToken = _loadToken;
    // A stray JS-bridge 'ended' for THIS song arriving just after the
    // hand-off (old element reporting late) must not advance again and
    // skip/wrap past the second song: the bridge action is throttled
    // against every handled track end, not only against itself. The
    // just_audio completion + tick backup still advance a genuinely
    // short next song, so nothing is lost by throttling the backup.
    _lastEndedActionMs = DateTime.now().millisecondsSinceEpoch;
    try {
      if (sleep.value.$1 == SleepMode.endOfTrack) {
        _wantPlaying = false;
        sleep.value = (SleepMode.off, null);
        _pushMediaSession(force: true);
        await _cur.pause();
        await _cur.seek(Duration.zero);
        return;
      }
      final ended = current.value;
      if (queueModel.repeat == q.RepeatMode.one) {
        final gap = _gapBetween(ended, ended);
        if (gap == null) {
          await _cur.seek(Duration.zero);
          await _cur.play();
        } else {
          // the same song again, after the same short silence
          await _cur.pause();
          await _cur.seek(Duration.zero);
          _beginGap(gap, _loadToken);
          _gapLoaded = true;
          _broadcast(_cur);
        }
        return;
      }
      if (_advanceQueue()) {
        // Auto-advance lands on a DIFFERENT song (see _advanceQueue):
        // dusra song play nahi ho raha, pehla hi repeat ho raha hai.
        await _playCurrent(
          afterGap: _gapBetween(ended, queueModel.current),
          autoAdvance: true,
        );
      } else if (settings.autoplay &&
          current.value != null &&
          !current.value!.isLocal) {
        await _extendWithRadio(current.value!, force: true);
        if (_advanceQueue()) {
          await _playCurrent(
            afterGap: _gapBetween(ended, queueModel.current),
            autoAdvance: true,
          );
        } else {
          _wantPlaying = false;
          _pushMediaSession(force: true);
          await _cur.pause();
        }
      } else {
        _wantPlaying = false;
        _pushMediaSession(force: true);
        await _cur.pause();
        await _cur.seek(Duration.zero);
      }
    } finally {
      _ending = false;
    }
  }

  // ── 4 times a second: prepare next deck, run crossfades, sleep timer ──
  Future<void> _onTick() async {
    // Lock-screen actions the JS bridge queued but the callback missed
    // (registration race / Dart suspended when iOS delivered the tap).
    if (webLockMode) {
      for (final a in MediaSessionBridge.drain()) {
        handleMediaAction(a.action, seekSeconds: a.seek);
      }
    }
    // 2.0.26: 5-second state refresh (20 x 250ms tick), web only.
    if (webLockMode && ++_ticksSinceRefresh >= 20) {
      _ticksSinceRefresh = 0;
      refreshNowState();
    }
    _maybeSaveResume(); // 1.4.5: last song + spot survive Byte being closed
    final p = _cur;
    if (_deckToken == _loadToken && p.processingState == ProcessingState.ready)
      _deckReady = true;
    if (!loading.value &&
        _deckIsCurrent &&
        p.playing &&
        p.processingState == ProcessingState.ready)
      _notePosition(current.value, p.position);
    if (!loading.value && _deckIsCurrent && p.playing) {
      // Web: element ki position hi sach hai; just_audio position
      // peeche reh sakti hai aur 5s refresh ki sahi position ko
      // overwrite kar deti thi (lyrics/timestamp galat).
      final st = webLockMode ? webAudioState() : null;
      if (st != null && (st.src.isEmpty || _srcMatches(st.src))) {
        clock.set(st.posMs, playing: lockPlaying, speed: p.speed);
      } else {
        clock.set(
          p.position.inMilliseconds,
          playing: p.processingState == ProcessingState.ready,
          speed: p.speed,
        );
      }
    }
    _watchdog(p);
    // Gap timer throttled in background/lock screen: tick starts it late rather than never.
    if (inGap && gapEndsAt != null && DateTime.now().isAfter(gapEndsAt!))
      _gapElapsed();
    // Backup auto-advance: if the completion event was missed/coalesced
    // (background/lock screen, web, Windows), the tick still moves on.
    // _ending/_fading/inGap guards inside keep it to exactly one advance.
    if (!loading.value &&
        !_fading &&
        !_ending &&
        !inGap &&
        _endedToken != _loadToken &&
        _deckToken == _loadToken &&
        p.processingState == ProcessingState.completed &&
        current.value != null) {
      final it = current.value!;
      if (_endedEarly(p)) {
        unawaited(
          _handleLoadError(
            it,
            StateError('the stream ended early'),
            _resumeAt(it, p.position),
          ),
        );
      } else {
        unawaited(_onTrackEnded());
      }
      return;
    }
    // 2.0.13 silent-deck watchdog: music is wanted, the next song is
    // loaded and showing (thumbnail/metadata updated), but the deck is
    // not actually playing — a dropped play() in foreground, lock
    // screen or another app. The old watchdog only counted stalls while
    // p.playing was true, so this sat silent forever. Nudge play a few
    // times, then reload the song fresh; never fight a hand pause
    // (_wantPlaying false), the gap, a fade, or a load in flight.
    // Position frozen is the signal (just_audio `playing` is only intent
    // and reads true for a dropped play). Near the end is excluded: the
    // completion/backup-advance path owns that.
    final silentDurMs = p.duration?.inMilliseconds;
    // Web truth is the element itself (see _playDeckNow): event
    // position is sparse/frozen while sounding, and nudging on it
    // stuttered healthy playback. No bridge state = no nudge.
    final webSt = webLockMode ? webAudioState() : null;
    final rawPosMs = webLockMode ? (webSt?.posMs ?? -1) : (_eventPosMs[p] ?? 0);
    if (_wantPlaying &&
        (!webLockMode || webSt != null) &&
        // Element baja raha hai (not paused, ready) = sounding, chahe
        // position report frozen lage: nudge pause/play cycle banata
        // tha aur icon flip karta tha. Sirf paused/stalled element.
        (!webLockMode || (webSt!.paused || webSt.readyState < 2)) &&
        remote == null &&
        !loading.value &&
        !inGap &&
        !_fading &&
        _deckToken == _loadToken &&
        current.value != null &&
        (silentDurMs == null || rawPosMs < silentDurMs - 2000) &&
        (p.processingState == ProcessingState.ready ||
            p.processingState == ProcessingState.buffering ||
            p.processingState == ProcessingState.loading)) {
      if (_silentToken != _loadToken || rawPosMs != _silentPosMs) {
        _silentNudges = 0; // raw position moved (or new song): sounding
        _silentToken = _loadToken;
        _silentPosMs = rawPosMs;
        _silentSince = DateTime.now();
      }
      final silentFor = DateTime.now().difference(_silentSince!);
      // Element paused while wanted = dropped play: nudge at 2.5 s.
      // Element not paused but currentTime frozen is a rarer true
      // stall: give buffering a full 6 s before touching it, so a
      // healthy song is never pause/play-interrupted.
      final silentLimit = (webLockMode && !(webSt?.paused ?? true))
          ? const Duration(seconds: 6)
          : const Duration(milliseconds: 2500);
      if (silentFor > silentLimit) {
        _silentSince = DateTime.now();
        _silentNudges++;
        // Escalate to a reload only when platform events are arriving
        // yet the raw position is frozen (truly stuck). If events are
        // sparse on this platform, keep nudging play (harmless when
        // already sounding) instead of reloading a healthy song.
        final eventsFresh = webLockMode
            ? (webSt?.paused ?? false)
            : DateTime.now().millisecondsSinceEpoch - (_eventAtMs[p] ?? 0) <
                  3000;
        if (_silentNudges <= 3 || !eventsFresh) {
          if (_silentNudges > 6) _silentNudges = 0;
          _playDeck(_loadToken);
        } else if (!_recovering) {
          _silentNudges = 0;
          unawaited(
            _handleLoadError(
              current.value!,
              StateError('deck silent: play never started'),
              _resumeAt(current.value!, p.position),
            ),
          );
        }
      }
    } else {
      _silentSince = null;
      if (p.playing) _silentNudges = 0;
    }
    _sleepTick();
    _easeTick();
    topUpRadio(); // 1.4.5: similar songs ahead from the song's start
    if (_fading) return; // the fade timer runs the blend
    final dur = p.duration;
    if (dur == null || !p.playing || queueModel.repeat == q.RepeatMode.one)
      return;
    final ms = dur.inMilliseconds;
    final pos = p.position.inMilliseconds;
    if (_automixOn) {
      _automixTick(ms, pos);
      return;
    }
    final upcoming = queueModel.nextItem;
    final together =
        upcoming != null &&
        current.value != null &&
        keepTogether(current.value!, upcoming);
    final plan = CrossfadePlan(
        (together || webLockMode) ? 0 : settings.crossfadeSeconds);
    final nextIdx = queueModel.peekNext();
    // Near the end of the queue with autoplay on: fetch more first.
    if (nextIdx == null &&
        settings.autoplay &&
        current.value != null &&
        !current.value!.isLocal &&
        pos > ms - 30000 &&
        !_extendingRadio) {
      unawaited(_extendWithRadio(current.value!));
      return;
    }
    final next = queueModel.nextItem;
    if (next == null) return;
    // "Load the next song early" (Settings → Performance); crossfade always needs it.
    // Web lock screen: prepare from ~4 s in, not the last 20 s — background
    // timers/fetches are throttled, so the next link + audio must already be
    // resolved and buffering long before this song ends.
    final prepareAtMs = webLockMode ? 4000 : plan.prepareAt(ms);
    if (!webLockMode &&
        (settings.preloadNext || plan.effectiveMs(ms) > 0) &&
        pos >= prepareAtMs &&
        _preparedOnIdle?.id != next.id &&
        !_preparing) {
      unawaited(_prepareNext(next));
    }
    if (plan.effectiveMs(ms) > 0 &&
        pos >= plan.startNextAt(ms) &&
        // Never crossfade into a duplicate of the current song: the
        // song-end advance steps past it to the distinct next song.
        (current.value == null || !sameRecording(next, current.value!)) &&
        _preparedOnIdle?.id == next.id &&
        // Web background: no deck-swap transition (iOS refuses play on
        // the never-unlocked element); same-deck advance at song end.
        !(webLockMode && pageHidden()) &&
        sleep.value.$1 != SleepMode.endOfTrack) {
      _startTransition(null, plan.effectiveMs(ms));
    }
  }

  // ── Automix ───────────────────────────────────────────────────────────
  TransitionPlan? _activePlan;
  String? _nextPrepFor;
  String? _orderedFor;
  Timer? _startTimer;
  Timer? _fadeTimer;

  /// Gets the song now playing analysed (its outro decides the blend).
  void _automixKick(Item it) {
    if (!_automixOn || it.isDav) return;
    unawaited(automix!.prepare(it, preferMp4: _needsMp4));
    // Automix performance "Best": the next two songs are fetched and read ahead too.
    if (settings.automixPerformance >= 2) {
      for (final n
          in queueModel.playOrder.skip(queueModel.position + 1).take(2)) {
        if (!n.isLocal) unawaited(automix!.prepare(n, preferMp4: _needsMp4));
      }
    }
    final keep = {
      it.id,
      ...queueModel.playOrder
          .skip(queueModel.position + 1)
          .take(4)
          .map((e) => e.id),
    };
    unawaited(automix!.trim(keep));
  }

  /// The plan for handing the current song over to [next], from whatever
  /// is known right now (falls back to a plain crossfade).
  TransitionPlan planFor(Item cur, Item next, int durMs) {
    final a = automix?.analysisOf(cur.id);
    final b = automix?.analysisOf(next.id);
    final norm = _normalizeNow;
    final plan = planTransition(
      outDurationMs: durMs,
      out: a,
      inDurationMs: next.durationSec == null ? null : next.durationSec! * 1000,
      inn: b,
      seconds: settings.automixSeconds,
      mode: settings.automixSmart ? AutomixMode.smart : AutomixMode.simple,
      outFallbackGain: _gains[cur.id] ?? 1,
      inFallbackGain: _gains[next.id] ?? 1,
    );
    if (!norm) {
      return TransitionPlan(
        startAtMs: plan.startAtMs,
        incomingFromMs: plan.incomingFromMs,
        fadeMs: plan.fadeMs,
        tempoRatio: plan.tempoRatio,
        beatMatched: plan.beatMatched,
        bassSwap: plan.bassSwap,
        outFadesItself: plan.outFadesItself,
        kind: plan.kind,
      );
    }
    return plan;
  }

  void _automixTick(int ms, int pos) {
    final cur = current.value;
    if (cur == null) return;
    final next0 = queueModel.nextItem;
    // Near the end of the queue with autoplay on: fetch more first.
    if (next0 == null) {
      final endA = automix!.analysisOf(cur.id)?.audioEndMs ?? ms;
      if (settings.autoplay &&
          !cur.isLocal &&
          pos > endA - 45000 &&
          !_extendingRadio)
        unawaited(_extendWithRadio(cur));
      return;
    }
    // Smart shuffle: among the next few, play the one that blends best.
    if (queueModel.shuffle &&
        settings.automixSmart &&
        settings.automixSmartShuffle &&
        _orderedFor != cur.id &&
        pos >= 2000) {
      _orderedFor = cur.id;
      _smartOrder(cur);
    }
    final next = queueModel.nextItem!;
    // Fetch + analyse the next song early (a few seconds in, or right away for short songs).
    if (_nextPrepFor != next.id &&
        (pos >= 4000 || ms - pos < 60000) &&
        !next.isDav) {
      _nextPrepFor = next.id;
      unawaited(automix!.prepare(next, preferMp4: _needsMp4));
    }
    // 1.4.5 (Apurba: "pichle wale version mah automix sahi tha, aise hi
    // karna bas 2-3 wait karna uske bad"): Automix keeps its matched
    // loudness and trims dead air, but never overlaps. The song plays out
    // (silence at its very end cut with a short fade), then the gap, then
    // the next song from where its music starts.
    final endA = automix!.analysisOf(cur.id)?.audioEndMs ?? ms;
    final endAt = min(endA, ms);
    final from = automix!.analysisOf(next.id)?.audioStartMs ?? 0;
    final fetching = automix!.isPreparing(next.id);
    if (pos >= endAt - 20000 &&
        (!fetching || pos >= endAt - 8000) &&
        (_preparedOnIdle?.id != next.id || (_idleFrom ?? 0) != from) &&
        !_preparing &&
        _prepTries < 3) {
      _prepTries++;
      unawaited(_prepareNext(next, from: from));
      return;
    }
    if (sleep.value.$1 == SleepMode.endOfTrack && endAt >= ms - 300) return;
    // Dead air at the end (more than a second): fade out and end there.
    // The tick runs every 250 ms, so arm the fade a full tick early and
    // let it follow the deck's position (see _fadeOutAndEnd): the cut
    // then lands on the music's end whatever phase the tick was in.
    // Arming half a tick early and timing the fade by the wall clock
    // still overshot by up to a half tick plus a fade step (cut at
    // 20.12-20.19 s for a 20 s ending: 2.0.4 QA, 2.0.23 CI).
    if (endAt < ms - 1000 &&
        pos >= endAt - tailFadeMs - 250 &&
        _tailFor != cur.id) {
      _tailFor = cur.id;
      _fadeOutAndEnd(cur.id, endAt);
    }
  }

  /// The short fade where Automix cuts a song's silent ending.
  int tailFadeMs = 600;
  String? _tailFor;
  int _prepTries = 0;
  Timer? _tailTimer;

  /// Fades the deck out over the last [tailFadeMs] before [endAtMs]
  /// (where the music ends and the dead air begins), then ends the
  /// track there. The fade follows the deck's position, not the wall
  /// clock, so when it was armed (up to a 250 ms tick early, or late
  /// after a seek into the silence) cannot move the cut: volume reaches
  /// zero and the deck pauses as the position reaches [endAtMs]. The
  /// wall-clock cap only fires if the position stalls (buffering), so a
  /// hung deck still moves on instead of sitting in the silence.
  void _fadeOutAndEnd(String id, int endAtMs) {
    final token = _loadToken;
    final deck = _cur;
    final from = deck.volume;
    final started = DateTime.now().millisecondsSinceEpoch;
    var done = false;
    _tailTimer?.cancel();
    Future<void> step(Timer t) async {
      if (done) return;
      if (token != _loadToken ||
          current.value?.id != id ||
          deck != _cur ||
          !deck.playing) {
        done = true;
        t.cancel();
        if (deck.volume < from) {
          unawaited(deck.setVolume(_gainFor(current.value)));
        }
        return;
      }
      final posMs = deck.position.inMilliseconds;
      final elapsed = DateTime.now().millisecondsSinceEpoch - started;
      final k = ((posMs - (endAtMs - tailFadeMs)) / max(1, tailFadeMs))
          .clamp(0.0, 1.0);
      unawaited(deck.setVolume(from * (1 - k)));
      if (posMs < endAtMs && elapsed < tailFadeMs + 750) return;
      done = true;
      t.cancel();
      _tailTimer = null;
      await deck.pause();
      await deck.setVolume(_gainFor(current.value));
      if (token != _loadToken) return;
      await _onTrackEnded();
    }

    _tailTimer = Timer.periodic(const Duration(milliseconds: 20), step);
    // Already into the silence (a seek landed there): end now, not a
    // fade-step later.
    if (deck.position.inMilliseconds >= endAtMs) {
      final t = _tailTimer!;
      Timer(Duration.zero, () => unawaited(step(t)));
    }
  }

  void _smartOrder(Item cur) {
    final a = automix!.analysisOf(cur.id);
    final start = queueModel.position + 1;
    final upcoming = queueModel.playOrder.skip(start).take(4).toList();
    if (upcoming.length < 2) return;
    final pick = pickSmoothestNext(a, [
      for (final u in upcoming) automix!.analysisOf(u.id),
    ]);
    if (pick > 0) {
      queueModel.move(start + pick, start);
      _preparedOnIdle = null;
      _queueChanged();
    }
    // On Wi-Fi, get the next few analysed so the following picks can be smart too.
    if (_onWifi) {
      () async {
        for (final u in upcoming.skip(1)) {
          if (u.isDav || automix!.analysisOf(u.id) != null) continue;
          await automix!.prepare(u, preferMp4: _needsMp4);
        }
      }();
    }
  }

  bool _preparing = false;
  int? _idleFrom;
  DateTime? _preparedAt;
  AudioStream? _preparedStream;

  /// A prepared next song older than this is fetched afresh when it starts.
  Duration preparedMaxAge = const Duration(hours: 5);

  bool _preparedIsStale() {
    if (_idle.processingState == ProcessingState.idle)
      return true; // its link broke while waiting
    final at = _preparedAt;
    if (at == null || DateTime.now().difference(at) > preparedMaxAge)
      return true;
    return _preparedStream?.expired ?? false;
  }

  Future<void> _prepareNext(Item next, {int? from}) async {
    if (webLockMode) return; // single element: nothing to prepare on
    _preparing = true;
    try {
      final src = await _sourceFor(next);
      // Queue moved on (skip/tap/advance) or a fade owns the idle deck
      // while the link fetched: loading it now would cut the outgoing
      // song or mark a deck prepared for a song that is no longer next.
      if (queueModel.nextItem?.id != next.id || _fading) return;
      final deck = _idle;
      await _load(
        deck,
        src,
        preload: true,
        initialPosition: from == null || from <= 0
            ? null
            : Duration(milliseconds: from),
      );
      _idleFrom = from ?? 0;
      _preparedAt = DateTime.now();
      _preparedStream = _streamFor[next.id] ?? resolver.cached(next.id);
      await deck.setVolume(0);
      await deck.setSpeed(settings.speed);
      // Revalidate after the load: if the queue moved on meanwhile
      // (the song already advanced, a tap replaced the queue, decks
      // swapped), this deck no longer holds the upcoming song — do
      // not mark it prepared, or a later Next swaps to a stale deck
      // and the previous song sounds under the new title.
      if (queueModel.nextItem?.id != next.id || _idle != deck || _fading) {
        if (_preparedOnIdle?.id == next.id) _preparedOnIdle = null;
        return;
      }
      _preparedOnIdle = next;
    } catch (_) {
      _preparedOnIdle = null;
    } finally {
      _preparing = false;
    }
  }

  Future<void> _startTransition(TransitionPlan? plan, int fadeMs) async {
    if (webLockMode) return; // ended -> _onTrackEnded is the only advance
    final incoming = queueModel.nextItem;
    // The prepared deck holds [incoming]; if that is a duplicate of the
    // current song, transitioning would replay the first song. Leave
    // the queue alone — song-end advance steps past the duplicate.
    if (_fading ||
        incoming == null ||
        (current.value != null && sameRecording(incoming, current.value!)) ||
        _preparedOnIdle?.id != incoming.id ||
        !_advanceQueue())
      return;
    ++_loadToken; // a new play (stats, pending loads)
    _startTimer?.cancel();
    _startTimer = null;
    _fading = true;
    _fadeStartAt = DateTime.now().millisecondsSinceEpoch;
    _activePlan = plan;
    _fadeMs = max(1, fadeMs);
    _fadingOut = _cur;
    _outGain = _gainFor(current.value) / (_duck == 0 ? 1 : _duck);
    if (plan != null && _normalizeNow) _gains[incoming.id] = plan.inGain;
    _cur = _idle;
    _idle = _fadingOut!;
    _preparedOnIdle = null;
    _deckToken = _loadToken;
    _deckReady = _cur.processingState == ProcessingState.ready;
    current.value = incoming;
    _publish(mediaItemFor(incoming));
    _publishArt(incoming);
    if (settings.saveHistory) unawaited(library.addHistory(incoming));
    _automixKick(incoming);
    currentStream.value = _preparedStream ?? _streamFor[incoming.id];
    _setExpectedWebSrc(currentStream.value?.url);
    final incomingDeck = _cur;
    unawaited(incomingDeck.setVolume(0));
    final from = plan?.incomingFromMs ?? 0;
    if (plan != null && (_idleFrom ?? 0) != from) {
      // loaded before the plan settled: jump to the planned entry point first
      try {
        await incomingDeck.seek(Duration(milliseconds: from));
      } catch (_) {}
    }
    if (!_fading || _cur != incomingDeck) return; // cancelled meanwhile
    if (plan != null && plan.tempoRatio != 1) {
      unawaited(incomingDeck.setSpeed(settings.speed * plan.tempoRatio));
      _ease = (plan, DateTime.now().millisecondsSinceEpoch);
    } else {
      _ease = null;
    }
    if (plan != null && plan.bassSwap) {
      final (_, inCut) = plan.lowCut(0);
      _setLowCut(incomingDeck, inCut);
    }
    _fadeStartAt = DateTime.now().millisecondsSinceEpoch;
    _playDeck(_loadToken); // verified start, not fire-and-forget
    clock.set(
      from,
      playing: true,
      hard: true,
      speed: settings.speed * (plan?.tempoRatio ?? 1),
    );
    _broadcast(_cur);
    _fadeTimer?.cancel();
    _fadeTimer = Timer.periodic(
      const Duration(milliseconds: 40),
      (_) => _fadeTick(),
    );
  }

  final Map<AudioPlayer, double> _cutNow = {};

  /// Every bass-swap step (deck 0 = outgoing at the time, for tests).
  @visibleForTesting
  final List<double> lowCutTrace = [];

  void _setLowCut(AudioPlayer p, double amount) {
    final eq = equalizer;
    if (eq == null) return;
    final a = (amount * 20).round() / 20; // steps of 5 %
    if ((_cutNow[p] ?? 0) == a) return;
    _cutNow[p] = a;
    lowCutTrace.add(a);
    if (eq.ios) {
      final f = _deckFile[p];
      if (f != null) unawaited(eq.setIosLowCut(f.split('/').last, a));
    } else {
      final de = _deckEq[p];
      if (de != null) unawaited(eq.setDeckLowCut(de, a));
    }
  }

  void _fadeTick() {
    if (!_fading) return;
    final t = (DateTime.now().millisecondsSinceEpoch - _fadeStartAt) / _fadeMs;
    final plan = _activePlan;
    final (outV, inV) = plan?.volumes(t) ?? CrossfadePlan.volumes(t);
    _fadingOut?.setVolume(outV * _outGain * _duck);
    _cur.setVolume(inV * _gainFor(current.value));
    if (plan != null && plan.bassSwap) {
      final (outCut, inCut) = plan.lowCut(t);
      final out = _fadingOut;
      if (out != null) _setLowCut(out, outCut);
      _setLowCut(_cur, inCut);
    }
    if (t >= 1) _cancelFade(finishIncoming: true, natural: true);
  }

  /// Tempo nudge of the incoming song, eased back to normal after the blend.
  (TransitionPlan, int)? _ease;
  void _easeTick() {
    final e = _ease;
    if (e == null) return;
    final (plan, started) = e;
    final ms = DateTime.now().millisecondsSinceEpoch - started;
    final want = settings.speed * plan.speedAt(ms);
    if ((_cur.speed - want).abs() > 0.0015) unawaited(_cur.setSpeed(want));
    if (ms >= plan.fadeMs + TransitionPlan.tempoEaseMs) {
      _ease = null;
      if (_cur.speed != settings.speed)
        unawaited(_cur.setSpeed(settings.speed));
    }
  }

  void _cancelFade({required bool finishIncoming, bool natural = false}) {
    _startTimer?.cancel();
    _startTimer = null;
    if (!_fading) {
      if (!natural && _ease != null) {
        _ease = null;
        unawaited(_cur.setSpeed(settings.speed));
      }
      return;
    }
    _fading = false;
    _fadeTimer?.cancel();
    _fadeTimer = null;
    final out = _fadingOut;
    _fadingOut = null;
    if (out != null) {
      _setLowCut(out, 0);
      out.stop();
      unawaited(out.setSpeed(settings.speed));
    }
    _setLowCut(_cur, 0);
    if (!natural && _ease != null) {
      // interrupted (skip / seek / pause): no half-finished tempo nudge
      _ease = null;
      unawaited(_cur.setSpeed(settings.speed));
    }
    _activePlan = null;
    if (finishIncoming) {
      _cur.setVolume(_gainFor(current.value));
    } else {
      // Abandoned blend (a new tap): the incoming deck must not keep
      // sounding under the next song's title.
      unawaited(_cur.stop().then((_) {}, onError: (_) {}));
    }
  }

  void _sleepTick() {
    final (mode, at) = sleep.value;
    if (mode != SleepMode.timer || at == null) return;
    final left = at.difference(DateTime.now()).inMilliseconds;
    if (left <= 0) {
      sleep.value = (SleepMode.off, null);
      _holdGap();
      _wantPlaying = false; // sleep pause is a real pause on the lock screen
      _pushMediaSession(force: true);
      _cur.pause().then((_) => _cur.setVolume(_gainFor(current.value)));
    } else if (left < 10000) {
      _cur.setVolume(sleepFadeVolume(left) * _gainFor(current.value));
    }
  }

  // ── what the notification / lock screen shows ─────────────────────────
  void _broadcast(AudioPlayer p) {
    if (p != _cur) return;
    if (remote != null) {
      remoteChanged();
      return;
    }
    // While a tapped song loads the deck still holds the old one: report
    // the new song's intent and frozen spot, not the old song's progress
    // (2.0.4 QA: lock-screen seek bar jumped with the previous song).
    // Web: intent hi icon hai. Deck ka pal-bhar ka paused (retry
    // pause/play, buffering) broadcast hota toh Control Center icon
    // har ~1 sec flip karta tha (Apu video).
    final playingNow = webLockMode
        ? (lockPlaying || (loading.value && playing))
        : (loading.value ? playing : (p.playing || inGap));
    // 2.0.26 icon-flip fix: duplicate playbackState audio_service_web
    // tak mat bhejo — woh har state par mediaSession.playbackState
    // likhta hai aur dusre writers se takra kar icon flip karta tha.
    // Sirf asal change (play/pause/processing/index/seek jump) ya
    // 5-second refresh par naya state jaye. Key mein woh sab ho jo
    // state mein dikhta hai — speed/gap/song chhuta toh asal change
    // dab jata tha (paused speed change, gap khatam hone par speed
    // 0 hi rehna, Listen together guest ka na uthna: CI 2.0.26).
    // during the pause between songs (and while a tapped song loads)
    // the next one waits at its start: no fake progress
    // Web lock screen: speed 0 reads as paused to iOS and kills the
    // session during the hand-off; report the real rate while playing
    // is intended (position itself stays frozen in the clock).
    final bcSpeed =
        (loading.value ||
            !_deckIsCurrent ||
            (inGap && !p.playing) ||
            p.processingState == ProcessingState.buffering ||
            p.processingState == ProcessingState.loading)
        ? (webLockMode && playingNow ? settings.speed : 0.0)
        : p.speed;
    final bcPosMs = (_restoredAt ??
            (loading.value || !_deckIsCurrent || webLockMode
                ? Duration(milliseconds: clock.nowMs)
                : p.position))
        .inMilliseconds;
    final bcKey =
        '$playingNow|${p.processingState}|${queueModel.position}|${current.value?.id}|$inGap|$bcSpeed|${settings.speed}|${error.value}|${queueModel.shuffle}|${queueModel.repeat}|$_userStopped|${loading.value}|${p.duration?.inMilliseconds}';
    final bcNow = DateTime.now().millisecondsSinceEpoch;
    final bcElapsed = bcNow - _lastBcAtMs;
    // Expected spot pichle bheje hue speed se: gap/paused mein speed 0
    // hai, position wahi rukni chahiye, aage badhti hui nahi.
    final bcExpected = _lastBcPosMs + (bcElapsed * _lastBcSpeed).round();
    if (bcKey == _lastBcKey &&
        bcElapsed < 5000 &&
        (bcPosMs - bcExpected).abs() < 1500) {
      return;
    }
    _lastBcKey = bcKey;
    _lastBcPosMs = bcPosMs;
    _lastBcAtMs = bcNow;
    _lastBcSpeed = bcSpeed;
    playbackState.add(
      PlaybackState(
        controls: [
          MediaControl.skipToPrevious,
          if (playingNow) MediaControl.pause else MediaControl.play,
          MediaControl.skipToNext,
        ],
        systemActions: lockScreenActions,
        androidCompactActionIndices: const [0, 1, 2],
        processingState: lockScreenState(
          error.value != null
              ? AudioProcessingState.error
              : (loading.value
                    ? AudioProcessingState.loading
                    : const {
                        ProcessingState.idle: AudioProcessingState.idle,
                        ProcessingState.loading: AudioProcessingState.loading,
                        ProcessingState.buffering:
                            AudioProcessingState.buffering,
                        ProcessingState.ready: AudioProcessingState.ready,
                        ProcessingState.completed:
                            AudioProcessingState.completed,
                      }[p.processingState]!),
          hasSong: current.value != null,
          stopped: _userStopped,
          playing: playingNow,
        ),
        playing: playingNow,
        updatePosition:
            _restoredAt ??
            (loading.value || !_deckIsCurrent || webLockMode
                ? Duration(milliseconds: clock.nowMs)
                : p.position),
        bufferedPosition: loading.value || !_deckIsCurrent
            ? Duration(milliseconds: clock.nowMs)
            : p.bufferedPosition,
        speed: bcSpeed,
        queueIndex: queueModel.position < 0 ? null : queueModel.position,
        shuffleMode: queueModel.shuffle
            ? AudioServiceShuffleMode.all
            : AudioServiceShuffleMode.none,
        repeatMode: switch (queueModel.repeat) {
          q.RepeatMode.off => AudioServiceRepeatMode.none,
          q.RepeatMode.one => AudioServiceRepeatMode.one,
          q.RepeatMode.all => AudioServiceRepeatMode.all,
        },
        errorMessage: error.value,
      ),
    );
    // the real duration once the stream is open (not while loading: the
    // deck's duration is still the previous song's — 2.0.4 QA)
    _pushMediaSession();
    final d = p.duration;
    final mi = mediaItem.value;
    if (_deckIsCurrent &&
        d != null &&
        mi != null &&
        mi.duration != d &&
        mi.id == current.value?.id) {
      _publish(mi.copyWith(duration: d));
    }
  }

  @override
  Future<void> onTaskRemoved() async {
    // Settings → Miscellaneous → "Stop music on close from recents".
    // 1.4.5: otherwise a paused song stays on the lock screen / notification
    // too (it used to be stopped and vanish when Byte was swiped away).
    saveResumePoint();
    if (settings.stopOnClose) await stop();
  }

  // ── 1.4.5: the lock screen keeps the song; last song survives a close ──
  // Apurba: "song off ho phir bhi lock screen mein show karna chahiye".
  bool _userStopped = false; // Stop pressed / notification swiped
  Duration? _restoredAt; // restored after Byte was closed, not loaded yet
  int _resumeSavedAt = 0;
  String? _resumeSavedId;
  bool _resumeSavedPlaying = false;

  /// The library key the resume point is kept under.
  static const resumeKey = 'resume_point';

  /// What the lock screen / notification is told. A paused song (after
  /// Pause, at the end of the queue, a deck that went idle, or restored after
  /// a close) is "ready, paused": Android keeps the media notification and
  /// lock-screen controls with a play button. Only Stop gives "idle", which
  /// removes them.
  @visibleForTesting
  static AudioProcessingState lockScreenState(
    AudioProcessingState s, {
    required bool hasSong,
    required bool stopped,
    required bool playing,
  }) {
    if (!hasSong || stopped) return s;
    if (s == AudioProcessingState.idle) return AudioProcessingState.ready;
    if (s == AudioProcessingState.completed && !playing)
      return AudioProcessingState.ready;
    return s;
  }

  void _maybeSaveResume() {
    final it = current.value;
    if (it == null || remote != null || _restoredAt != null) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final pl = playing;
    if (it.id == _resumeSavedId &&
        pl == _resumeSavedPlaying &&
        (!pl || now - _resumeSavedAt < 5000))
      return;
    _resumeSavedId = it.id;
    _resumeSavedPlaying = pl;
    _resumeSavedAt = now;
    saveResumePoint();
  }

  /// Writes the queue, the song and its spot (Byte may be closed any time).
  void saveResumePoint() {
    final it = current.value;
    if (it == null) return;
    try {
      final r = ResumePoint.of(
        queueModel.playOrder,
        queueModel.position,
        // The clock/position getter, not the raw deck: during loading,
        // gap or a restored-but-unloaded song the deck holds the old
        // song (or 0) and would save the wrong spot.
        positionMs: inGap ? 0 : position.inMilliseconds,
        from: playingFrom.value,
      );
      if (r == null) return;
      final encoded = r.encode();
      // Web: synchronous localStorage first — IndexedDB (Hive) may not
      // flush before iOS kills a closed tab/PWA.
      if (webLockMode) MediaSessionBridge.saveResume(encoded);
      unawaited(library.put(resumeKey, encoded).catchError((Object _) {}));
    } catch (_) {}
  }

  /// Opened again after Byte was closed or killed: the last song comes back
  /// paused at its spot, on the player and the lock screen (nothing loads
  /// until Play).
  Future<bool> restoreLast() async {
    if (current.value != null || remote != null) return false;
    // Newest copy wins: localStorage (written synchronously on close)
    // vs Hive (may lag a few seconds / miss the final save on web).
    final fromHive = ResumePoint.decode(library.get(resumeKey));
    final fromWeb = webLockMode
        ? ResumePoint.decode(MediaSessionBridge.loadResume())
        : null;
    final r =
        (fromWeb != null &&
            (fromHive == null || fromWeb.savedAt.isAfter(fromHive.savedAt)))
        ? fromWeb
        : fromHive;
    if (r == null || r.items.isEmpty) return false;
    // Keep the SAME song current after dropping unplayable entries
    // (clamping the raw index landed on a different song).
    final wantedId = r.item.id;
    final playable = r.items.where((i) => i.isPlayable).toList();
    if (playable.isEmpty) return false;
    var at = playable.indexWhere((i) => i.id == wantedId);
    if (at < 0) at = r.index.clamp(0, playable.length - 1);
    queueModel.load(playable, start: at, shuffle: false);
    final it = queueModel.current;
    if (it == null) return false;
    _userStopped = false;
    // Saved in the last seconds of the song: reopening at the very end
    // would instantly skip; restart that song instead.
    final durMs = (it.durationSec ?? 0) * 1000;
    final posMs = (durMs > 0 && r.positionMs > durMs - 3000) ? 0 : r.positionMs;
    _restoredAt = Duration(milliseconds: posMs);
    playingFrom.value = r.from;
    current.value = it;
    _queueChanged();
    clock.set(posMs, playing: false);
    _publish(mediaItemFor(it));
    _publishArt(it);
    _broadcast(_cur);
    return true;
  }

  Future<void> disposeAll() async {
    _tick?.cancel();
    _fadeTimer?.cancel();
    _startTimer?.cancel();
    _duckTimer?.cancel();
    _gapT?.cancel();
    _tailTimer?.cancel();
    for (final s in _subs) {
      await s.cancel();
    }
    for (final subs in _deckSubs.values) {
      for (final s in subs) {
        await s.cancel();
      }
    }
    _deckSubs.clear();
    await _cur.dispose();
    if (!identical(_idle, _cur)) await _idle.dispose();
  }
}
