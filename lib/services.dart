import 'dart:async';
import 'package:flutter/foundation.dart';

import 'automix/automix_service.dart';
import 'core/innertube.dart';
import 'dj/dj_controller.dart';
import 'dj/dj_session.dart';
import 'dj/recommender.dart';
import 'dj/up_next.dart';
import 'dj/speech_input.dart';
import 'core/net.dart';
import 'core/streams.dart';
import 'data/account.dart';
import 'data/downloads.dart';
import 'data/library.dart';
import 'data/link_import.dart';
import 'data/listen_together.dart';
import 'data/local_music.dart';
import 'data/scrobble.dart';
import 'data/settings.dart';
import 'data/party_sound.dart';
import 'data/party_up_next.dart';
import 'data/spotify_account.dart';
import 'data/spotify_sync.dart';
import 'data/service_library.dart';
import 'audiolab/audio_lab.dart';
import 'data/playlist_import.dart' show PlaylistMatcher;
import 'data/stats.dart';
import 'data/play_log.dart';
import 'data/webdav.dart';
import 'data/playlist_import.dart' show matchToleranceSec;
import 'lyrics/lyrics_service.dart';
import 'lyrics/translate.dart';
import 'cast/cast_controller.dart';
import 'cast/cast_relay.dart';
import 'data/addons.dart';
import 'data/smb_source.dart';
import 'player/audio_route.dart';
import 'package:just_audio/just_audio.dart' show AudioSource;
import 'dart:io' show File, Platform;
import 'data/usage.dart';
import 'player/byte_handler.dart';
import 'data/cloud_sync.dart';
import 'core/models.dart' show Item;

/// Spotify Connect controller output: controls yaha se jaate hain,
/// gaana active device par hi bajta hai — is device par awaaz nahi.
class ConnectOutput implements RemoteOutput {
  final Services s;
  ConnectOutput(this.s);
  RemoteNow? get _now => s.sync.remoteNow.value;
  @override
  String get remoteName => s.sync.activeDeviceName.isEmpty ? 'another device' : s.sync.activeDeviceName;
  @override
  bool get remotePlaying => _now?.playing ?? false;
  @override
  int get positionMs {
    final n = _now;
    if (n == null) return 0;
    var ms = n.position.inMilliseconds;
    if (n.playing) ms += DateTime.now().difference(n.at).inMilliseconds;
    return ms < 0 ? 0 : ms;
  }

  @override
  Duration? get remoteDuration { final d = _now?.item?.durationSec; return d == null ? null : Duration(seconds: d); }
  String get _target {
    if (!s.sync.activeOnline) {
      s.player.notice.value = '$remoteName is offline. Tap "This device" to play here.';
    }
    return s.sync.activeDeviceId.value ?? '';
  }
  @override
  Future<void> load(Item it, {Duration? startAt}) {
    final q = s.player.queueModel;
    return s.sync.sendCommand(_target, 'play_items', items: q.playOrder, index: q.position, position: startAt ?? Duration.zero);
  }

  @override
  Future<void> remotePlay() => s.sync.sendCommand(_target, 'play');
  @override
  Future<void> remotePause() => s.sync.sendCommand(_target, 'pause');
  @override
  Future<void> remoteSeek(Duration d) => s.sync.sendCommand(_target, 'seek', position: d);
  @override
  Future<void> remoteVolume(double v) => s.sync.sendCommand(_target, 'volume', volume: v);
}

/// Everything the screens talk to, created once at start-up.
class Services {
  static late Services i;

  final Net net;
  final InnerTube yt;
  final StreamResolver resolver;
  final Library library;
  final Settings settings;
  final LyricsService lyrics;

  /// Lyrics translation (made on first use).
  late final LyricsTranslator translator = LyricsTranslator(lyrics.net);
  final Downloads downloads;
  final LocalMusic local;
  final Account account;
  final LinkImporter importer;
  final ByteAudioHandler player;
  final ListeningStats stats;
  final ListenTogether party;

  /// Your own ListenBrainz / Last.fm scrobbling.
  late final Scrobbler scrobbler = Scrobbler(net);

  /// Your own Spotify login (your developer app's Client ID).
  late SpotifyAccount spotify = SpotifyAccount(net);

  /// Settings → Audio Lab (equalizer, effects, transitions).
  final AudioLab lab = AudioLab();
  AudioLabEngine? labEngine;

  /// Keeps the connected account's Liked Songs and playlists in Byte.
  late SpotifySync spotifySync = SpotifySync(
    account: spotify,
    library: library,
    matcher: (tracks, onProgress) async {
      final m = await PlaylistMatcher(yt).matchAll(tracks, onProgress: onProgress);
      return [for (final x in m) x.chosen];
    },
  );

  /// Liked songs + playlists from every other music app you log in to.
  late final LibrarySync libSync = LibrarySync(
    library: library,
    matcher: (tracks, onProgress) async {
      final m = await PlaylistMatcher(yt).matchAll(tracks, onProgress: onProgress);
      return [for (final x in m) x.chosen];
    },
  );

  /// Your own WebDAV music server.
  late final WebDav webdav = WebDav(net);

  /// Your SMB share (Windows / NAS).
  late final SmbSource smb = SmbSource();

  /// Sources you add by link (your own server's addon).
  late final Addons addons = Addons(net);

  /// Where the sound goes (phone, headphones, Bluetooth, USB DAC) + volume.
  late final AudioRoute route = AudioRoute();

  /// Plays SMB songs to this phone's own player (loopback only).
  late final CastRelay localRelay = CastRelay();

  /// Chromecast / Google Cast speakers and TVs on the Wi-Fi.
  late final CastController cast = CastController(
    player: player,
    sourceFor: (it) async {
      if (it.isSmb) {
        final p = SmbSource.pathOf(it.id)!;
        final len = await smb.length(p);
        return RelaySource.custom(length: len, reader: (s, e) => smb.read(p, s, e), contentType: _mimeFor(p));
      }
      if (it.isAddon) {
        final s = await addons.stream(it.id);
        return RelaySource.url(s.url, _mimeFor(s.url.path), headers: s.headers);
      }
      return defaultCastSource(
        it,
        resolver: resolver,
        downloadedPath: (id) {
          final d = library.download(id);
          return d != null && File(d.path).existsSync() ? d.path : null;
        },
        quality: settings.wifiQuality,
      );
    },
  );

  static String _mimeFor(String path) {
    final ext = path.split('?').first.split('.').last.toLowerCase();
    return switch (ext) {
      'mp3' => 'audio/mpeg',
      'flac' => 'audio/flac',
      'wav' => 'audio/wav',
      'ogg' || 'opus' || 'oga' => 'audio/ogg',
      'webm' => 'audio/webm',
      'aiff' || 'aif' => 'audio/aiff',
      _ => 'audio/mp4',
    };
  }

  /// Hooks the player up to addons, SMB and the audio route (called once at start-up).
  String _usbMode = '';

  /// USB DAC: its own best rate, or bit-perfect (Playback settings).
  Future<void> applyUsbMixer() async {
    if (route.info.outputType != 'usb') {
      _usbMode = '';
      return;
    }
    final want = settings.bitPerfect ? 'bitperfect' : (settings.preferUsbDac ? 'best' : 'off');
    if (want == _usbMode) return;
    _usbMode = want;
    await route.usbMixer(want);
  }

  Future<void> wireSources() async {
    AudioRouteInfo.ownerName = () => settings.djName;
    addons.preferAtmos = () => settings.dolbyAtmos && route.info.atmos;
    matchToleranceSec = settings.trackLengthTolerance;
    settings.addListener(() => matchToleranceSec = settings.trackLengthTolerance);
    route.addListener(applyUsbMixer);
    settings.addListener(applyUsbMixer);
    await smb.open();
    await addons.open();
    await spotifySync.open();
    await libSync.open();

    lyrics
      ..order = (() => settings.lyricsOrder)
      ..off = (() => settings.lyricsOff)
      ..musixmatchKey = (() => settings.musixmatchKey)
      ..addonLyrics = addons.lyrics
      ..localPath = ((it) => it.id.startsWith('local:') ? it.id.substring(6) : null)
      ..canonicalAudio = player.canonicalAudioItem;
    player.onPhoneSpeaker = () => route.info.onPhoneSpeaker;
    // Smooth song change: next song's lyrics are fetched while this one
    // plays (stream + artwork are already prefetched by the player), so
    // Next shows words instantly instead of "Loading lyrics…".
    player.current.addListener(() {
      final order = player.queueModel.playOrder;
      final at = player.queueModel.position;
      if (at + 1 < order.length) lyrics.prefetch(order[at + 1]);
    });
    player.externalSource = (it) async {
      if (it.isAddon) {
        final s = await addons.stream(it.id);
        return AudioSource.uri(s.url, headers: s.headers.isEmpty ? null : s.headers);
      }
      if (it.isSmb) {
        final p = SmbSource.pathOf(it.id)!;
        await localRelay.start(loopbackOnly: true);
        final len = await smb.length(p);
        final u = localRelay.publish(RelaySource.custom(length: len, reader: (s, e) => smb.read(p, s, e), contentType: _mimeFor(p)));
        return AudioSource.uri(u);
      }
      return null;
    };
    // 1.4.1: up next / song radio ranked by the listener's own signals.
    // 1.4.5: always (a new listener gets the song's radio, deduped and
    // varied); the last songs played set the mood with the seed; a song
    // skipped by hand within 30 s sinks its artist at once.
    player.personalRadio = (seed, exclude) async {
      final t = TasteProfile.build(library: library, stats: stats, log: playLog);
      final played = player.queueModel.playOrder.take(player.queueModel.position + 1).toList().reversed.toList();
      final context = [...played.take(5), ...t.recent.take(5)];
      return [for (final p in await PersonalRadio.forSeed(yt, seed, t, exclude: exclude, context: context, count: 20)) p.item];
    };
    player.holdRadio = () => _dj?.active ?? false; // the DJ keeps its own set queued
    player.onUserSkip = (it, heardMs) {
      if (heardMs >= 30000) return;
      PersonalRadio.feedback.skip(it);
      player.dropRadioLike(it);
    };
  }

  /// Automix (fetch + analysis of upcoming songs); the player owns it.
  AutomixService? get automix => player.automix;

  /// Personal DJ (made on first use).
  DjController? _dj;
  DjController get dj => _dj ??= DjController(
    player: player,
    brain: DjBrain(library: library, stats: stats, yt: yt),
    settings: settings,
    recommender: DjRecommender.forPhone(yt: yt, library: library, stats: stats, log: playLog),
    library: library,
  );

  /// The Byte account (the person's Gmail) on Apurba's own server.
  CloudAccount? _cloud;
  CloudAccount get cloud => _cloud ??= CloudAccount(CloudAccount.makeClient(Backend.url, Backend.publishableKey));
  set cloud(CloudAccount v) => _cloud = v;

  /// Sync of everything made in Byte across devices signed in to the same Gmail.
  CloudSync? _sync;
  CloudSync get sync => _sync ??= CloudSync(
    backendFor: () => SupabaseSyncBackend(cloud.client),
    deviceId: settings.deviceId,
    platform: kIsWeb ? 'Web' : (defaultTargetPlatform == TargetPlatform.iOS ? 'iPhone' : (defaultTargetPlatform == TargetPlatform.windows ? 'Windows' : 'Android')),
    deviceName: () {
      final n = route.info.deviceName;
      if (n.isNotEmpty && n != 'This phone') return n;
      if (kIsWeb) return defaultTargetPlatform == TargetPlatform.iOS ? 'iPhone (web)' : 'Web browser';
      if (defaultTargetPlatform == TargetPlatform.windows) return 'Windows PC';
      return defaultTargetPlatform == TargetPlatform.iOS ? 'iPhone' : 'Android phone';
    },
    onApplied: cloudApplied,
  );
  set sync(CloudSync v) => _sync = v;

  /// Data from another device arrived: everything shown reads it again.
  void cloudApplied() {
    library.changed();
    settings.changed();
    unawaited(stats.reload());
    unawaited(playLog.reload());
    feedVersion.value++;
  }

  /// Starts syncing when signed in (now or later) and keeps "what's playing"
  /// up to date for the other devices.
  Future<void> startCloud() async {
    await cloud.restore();
    Future<void> follow() async {
      final uid = cloud.uid;
      if (uid != null) {
        await sync.start(uid);
      } else if (sync.active) {
        await sync.stop();
      }
    }

    cloud.addListener(() => unawaited(follow()));
    await follow();
    // Spotify Connect (shared web/Android/Windows): ek active
    // playback device, baki controller. Dusre device ka gaana yaha
    // apne aap NAHI bajta; controller se command active device ko
    // jaata hai aur gaana wahi bajta hai.
    sync.onConnectCommand = (cmd) {
      unawaited(() async {
        switch (cmd.action) {
          case 'play_items':
            if (cmd.items.isNotEmpty) {
              await player.playItems(cmd.items, start: cmd.index, startPaused: !cmd.playing);
              if (cmd.position > const Duration(seconds: 2)) await player.seek(cmd.position);
            }
          case 'play':
            await player.play();
          case 'pause':
            await player.pause();
          case 'next':
            await player.skipToNext();
          case 'prev':
            await player.skipToPrevious();
          case 'seek':
            await player.seek(cmd.position);
          case 'volume':
            if (cmd.volume != null) player.setAppVolume(cmd.volume!);
        }
      }());
    };
    sync.activeDeviceId.addListener(() => unawaited(_connectModeChanged()));
    sync.remoteNow.addListener(_connectViewChanged);
    void note({bool immediate = false}) {
      if (!sync.active) return;
      final q = player.queueModel;
      unawaited(sync.notePlaying(q.playOrder, q.position, player.position, playing: player.playing, immediate: immediate));
    }

    player.current.addListener(() => note(immediate: true));
    player.playbackState.map((s) => s.playing).distinct().listen((_) => note(immediate: true));
    Timer.periodic(const Duration(seconds: 30), (_) {
      if (player.playing) note();
    });
  }

  /// Every play with how much was heard (skips, full listens) for the DJ.
  final PlayLog playLog = PlayLog();

  /// Who uses Byte and how, for the owner's Admin screen (Settings → Your
  /// data → Share usage turns it off).
  UsageReporter? _usage;
  UsageReporter get usage => _usage ??= UsageReporter(
    client: () => cloud.client,
    deviceId: settings.deviceId,
    enabled: () => settings.shareUsage,
    deviceInfo: () => {
      'device_model': route.info.model ?? (route.info.deviceName == 'This phone' ? null : route.info.deviceName),
      'platform': kIsWeb ? 'Web' : (defaultTargetPlatform == TargetPlatform.iOS ? 'iOS' : 'Android'),
      'os_version': kIsWeb ? null : _osVersion(),
    },
  );
  set usage(UsageReporter v) => _usage = v;

  static String? _osVersion() {
    try {
      final v = Platform.operatingSystemVersion;
      final m = RegExp(r'(\d+(?:\.\d+)?)').firstMatch(v);
      return m?.group(1) ?? (v.length > 20 ? v.substring(0, 20) : v);
    } catch (_) {
      return null;
    }
  }

  /// The owner's numbers (Settings → Admin, only for his Gmail).
  AdminApi get admin => AdminApi(() => cloud.client);

  ConnectOutput? _connectOut;

  /// Active device badla: controller bano (yaha chup, control waha)
  /// ya active bano (yaha bajao). Cast chal raha ho toh haath nahi.
  Future<void> _connectModeChanged() async {
    if (player.remote != null && player.remote is! ConnectOutput) return;
    if (sync.isController) {
      _connectOut ??= ConnectOutput(this);
      if (player.remote == null) {
        player.remote = _connectOut;
        await player.pauseLocalForRemote();
      }
      _connectViewChanged();
    } else if (sync.isActiveDevice) {
      final wasController = player.remote is ConnectOutput;
      if (wasController) {
        // Transfer yaha aaya: wahi gaana, wahi jagah se yaha bajao.
        final now = sync.remoteNow.value;
        player.remote = null;
        if (player.current.value != null) {
          await player.resumeLocalAfterRemote(now?.position ?? Duration(milliseconds: player.clock.nowMs), play: now?.playing ?? true);
        }
      }
    }
  }

  /// Active device ka gaana badla: controller view wahi dikhaye,
  /// yaha awaaz bilkul nahi.
  void _connectViewChanged() {
    if (!sync.isController || player.remote is! ConnectOutput) return;
    final now = sync.remoteNow.value;
    if (now == null || now.item == null) return;
    player.syncRemoteView(now.items, now.index, now.position, playing: now.playing);
  }

  /// "Is device par bajao" — playback yaha transfer karo.
  Future<void> transferHere() async {
    final prev = sync.activeDeviceId.value;
    await sync.claimActive();
    if (prev != null && prev != sync.deviceId) {
      await sync.sendCommand(prev, 'pause');
    }
    await _connectModeChanged();
  }

  /// Playback dusre device par bhejo; yeh device controller ban jayega.
  Future<void> transferToDevice(ByteDevice d) async {
    final q = player.queueModel;
    final items = q.playOrder;
    final pos = Duration(milliseconds: player.clock.nowMs);
    final wasPlaying = player.playing;
    await sync.transferTo(d.id, d.name);
    if (items.isNotEmpty && player.current.value != null) {
      await sync.sendCommand(d.id, 'play_items', items: items, index: q.position, position: pos, playing: wasPlaying);
    }
    await _connectModeChanged();
  }

  /// Starts usage reporting: a "this phone is in use" ping now and every
  /// 10 minutes while playing, and each song listened to for 30 s or more.
  void startUsage() {
    unawaited(usage.ping(force: true));
    final since = DateTime.now();
    String? lastId;
    player.current.addListener(() {
      final now = player.current.value;
      if (now?.id == lastId) return;
      lastId = now?.id;
      // the play that just ended is the newest one in the play log
      final ev = playLog.events.where((e) => e.item.id != now?.id).firstOrNull;
      if (ev != null && ev.at.isAfter(since) && !_reported.contains(ev.at)) {
        _reported.add(ev.at);
        unawaited(usage.played(ev.item, Duration(milliseconds: ev.heardMs)));
      }
      unawaited(usage.ping());
    });
  }

  final Set<DateTime> _reported = {};

  /// The mic for talking to the DJ (a fake in tests).
  SpeechInput speech = PlatformSpeechInput();
  set dj(DjController v) => _dj = v;

  /// Bumps when the home feed should reload (sign-in, region change).
  final ValueNotifier<int> feedVersion = ValueNotifier(0);

  Services({
    required this.net,
    required this.yt,
    required this.resolver,
    required this.library,
    required this.settings,
    required this.lyrics,
    required this.downloads,
    required this.local,
    required this.account,
    required this.importer,
    required this.player,
    required this.stats,
    required this.party,
  }) {
    partySound = PartySound(
      lab: lab,
      link: ListenTogetherLink(party),
      readClassicEq: () => settings.eqEnabled,
      writeClassicEq: (on) => settings.eqEnabled = on,
    );
    partyUpNext = PartyUpNext(
      link: ListenTogetherLink(party),
      upcoming: () {
        final o = player.queueModel.playOrder;
        return o.sublist((player.queueModel.position + 1).clamp(0, o.length));
      },
      current: () => player.current.value,
      queueChanges: player.queueVersion,
      target: player.partyUpNext,
    );
  }

  /// Listen together → the host's sound, lent to guests who accept (1.4.2).
  late final PartySound partySound;

  /// Listen together → the host's next songs on every guest's Queue (1.4.5).
  late final PartyUpNext partyUpNext;
}
