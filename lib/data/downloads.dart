import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'package:hive_ce/hive.dart';
import 'package:path_provider/path_provider.dart';

import '../core/models.dart';
import '../core/net.dart';
import '../core/streams.dart';
import 'library.dart';
import 'settings.dart';
import 'tags.dart';
import 'web_download.dart';

enum DlState { queued, running, done, failed }

class DlTask {
  final Item item;
  DlState state;
  double progress;
  String? error;

  /// 2.0.28: attempts so far, and a generation counter so an abandoned
  /// (stalled) attempt finishing late can never overwrite its retry.
  int attempts = 0;
  int generation = 0;
  DateTime lastActivity = DateTime.now();
  DateTime notBefore = DateTime.fromMillisecondsSinceEpoch(0);

  /// Waiting for Wi-Fi is a choice, not a stall: the watchdog holds off.
  bool holdWatchdog = false;
  DlTask(this.item, {this.state = DlState.queued, this.progress = 0});
}

/// An attempt that was abandoned (stall watchdog / delete) unwinds with
/// this; the queue has already moved on without it.
class _Abandoned implements Exception {
  const _Abandoned();
}

/// Saves songs for offline listening, with title/artist/album/cover written
/// into the file itself (M4A) and kept in the library.
class Downloads extends ChangeNotifier {
  final StreamResolver resolver;
  final Library library;
  final Settings settings;
  final Net net;
  final Map<String, DlTask> tasks = {};
  final Map<String, Object> _runningTokens = {};
  int get _running => _runningTokens.length;
  static const maxParallel = 2;

  Downloads(this.resolver, this.library, this.settings, this.net);

  // ── 2.0.28 queue engine ─────────────────────────────────────────────
  // Liked → Download all downloaded only 1-2 songs: both parallel slots
  // could block forever on one hung resolve/fetch (no timeout anywhere),
  // so the rest of the queue never started, and a failed song was never
  // retried. Now every attempt runs under a stall watchdog (no progress
  // or stage change for [stallTimeout] = abandon + retry with a fresh
  // link), failures retry up to [maxAttempts] at the back of the queue,
  // and the pending queue is persisted so backgrounding/killing the app
  // resumes it instead of losing it. Same engine web/Android/Windows;
  // the web runs one at a time (browser download bursts get blocked).
  Duration stallTimeout = const Duration(seconds: 45);
  Duration webStallTimeout = const Duration(seconds: 150);
  Duration resolveTimeout = const Duration(seconds: 45);
  int maxAttempts = 3;
  Duration Function(int attempt) retryDelay = (a) => Duration(seconds: a * 3);
  Duration webSpacing = const Duration(milliseconds: 900);

  /// Test seam: replaces the real per-song runner.
  Future<void> Function(DlTask t, void Function(double) progress)? debugRunner;

  /// 2.0.28 stutter fix: true while a streamed song is playing. Downloads
  /// then run one at a time and fetchToFile is rate-capped (wired in
  /// main.dart), so Download all / Automix prefetch can never starve the
  /// playing song of bandwidth (gaana ruk-ruk ke aata tha).
  bool Function()? playbackStreaming;

  /// Test seam: run the web (sequential) engine on the VM.
  bool? debugForceWeb;
  bool get _web => debugForceWeb ?? kIsWeb;

  int get activeCount => tasks.values.where((t) => t.state == DlState.queued || t.state == DlState.running).length;
  int get doneCount => tasks.values.where((t) => t.state == DlState.done).length;
  int get failedCount => tasks.values.where((t) => t.state == DlState.failed).length;

  AppLifecycleListener? _life;

  /// Call once at startup: restore the persisted queue and resume it
  /// whenever the app comes back to the front (Android may freeze the
  /// process in the background; timers and sockets stall with it).
  void start() {
    _life ??= AppLifecycleListener(onResume: resumeDownloads);
    unawaited(restoreQueue());
  }

  /// Back in the foreground: abandon attempts that went silent while
  /// backgrounded and get the queue moving again.
  void resumeDownloads() {
    final now = DateTime.now();
    for (final t in tasks.values.toList()) {
      if (t.state == DlState.running && !t.holdWatchdog && now.difference(t.lastActivity) > stallTimeout) {
        t.generation++; // zombie attempt can no longer write anything
        _runningTokens.remove(t.item.id); // its slot is free again
        t.state = DlState.queued;
        t.progress = 0;
        t.notBefore = now;
        tasks.remove(t.item.id);
        tasks[t.item.id] = t; // back of the queue
      }
    }
    notifyListeners();
    _pump();
  }

  Box? _queueBox;
  Future<Box?> _box() async {
    if (_queueBox != null) return _queueBox;
    try {
      return _queueBox = await Hive.openBox('download_queue');
    } catch (_) {
      return null; // storage unavailable: queue still works this session
    }
  }

  void _persist() {
    if (_web) return; // browser downloads need the user's tap session
    unawaited(() async {
      final b = await _box();
      if (b == null) return;
      final pending = tasks.values.where((t) => t.state == DlState.queued || t.state == DlState.running).toList();
      await b.clear();
      await b.putAll({for (final t in pending) t.item.id: t.item.encode()});
    }());
  }

  /// Songs still pending when the app was last closed download now.
  Future<void> restoreQueue() async {
    if (_web) return;
    final b = await _box();
    if (b == null || b.isEmpty) return;
    final items = <Item>[];
    for (final v in b.values) {
      try {
        items.add(Item.decode(v as String));
      } catch (_) {}
    }
    if (items.isNotEmpty) enqueue(items);
  }

  /// Android/iOS save into Byte's library; the web hands each file to the
  /// browser's own Downloads (2.0.1: Liked → Download all works on web too).
  bool get supported => true;

  /// Web only: direct audio link for a song (wired in main.dart to the
  /// same resolver web playback uses).
  static Future<Uri?> Function(Item it, AudioQuality q)? webUrlFor;
  DlTask? task(String id) => tasks[id];

  Future<Directory> folder() async {
    Directory base;
    if (settings.downloadDir == 'external' && Platform.isAndroid) {
      base = (await getExternalStorageDirectory()) ?? await getApplicationDocumentsDirectory();
    } else {
      base = await getApplicationDocumentsDirectory();
    }
    final d = Directory('${base.path}/Byte Downloads');
    if (!await d.exists()) await d.create(recursive: true);
    return d;
  }

  /// Queues [items] and returns how many were newly queued. Already
  /// downloaded, queued, running and (on the web, where there is no
  /// library record) finished-this-session songs are skipped, so tapping
  /// Download all again does not re-download everything.
  int enqueue(Iterable<Item> items) {
    var queued = 0;
    for (final it in items) {
      if (!it.isPlayable || it.isLocal || library.isDownloaded(it.id)) continue;
      final t = tasks[it.id];
      if (t != null && t.state != DlState.failed) continue;
      tasks[it.id] = DlTask(it);
      queued++;
    }
    notifyListeners();
    _persist();
    _pump();
    return queued;
  }

  void _activity(DlTask t, int gen) {
    if (t.generation == gen) t.lastActivity = DateTime.now();
  }

  void _progress(DlTask t, int gen, double p) {
    if (t.generation != gen) return;
    t.lastActivity = DateTime.now();
    final v = p.clamp(0.0, 1.0);
    if ((v - t.progress).abs() >= 0.01 || v >= 1) {
      t.progress = v;
      notifyListeners();
    }
  }

  void _checkAlive(DlTask t, int gen) {
    if (t.generation != gen) throw const _Abandoned();
    _activity(t, gen);
  }

  void _pump() {
    final limit = _web || (playbackStreaming?.call() ?? false) ? 1 : maxParallel;
    while (_running < limit) {
      final now = DateTime.now();
      final next = tasks.values.where((t) => t.state == DlState.queued && !t.notBefore.isAfter(now)).firstOrNull;
      if (next == null) return;
      final token = Object();
      _runningTokens[next.item.id] = token;
      next.state = DlState.running;
      next.error = null;
      next.attempts++;
      final gen = ++next.generation;
      next.lastActivity = now;
      notifyListeners();
      _attempt(next, gen).whenComplete(() {
        // Only release the slot if this attempt still owns it (a resume
        // may have freed it and a retry may already hold a new one).
        if (identical(_runningTokens[next.item.id], token)) _runningTokens.remove(next.item.id);
        _persist();
        _pump();
      });
    }
  }

  /// One attempt under the stall watchdog. A hung resolve/fetch used to
  /// hold its slot forever; now silence for [stallTimeout] abandons the
  /// attempt (its late finish is ignored via the generation counter)
  /// and the song retries at the back of the queue with a fresh link.
  Future<void> _attempt(DlTask t, int gen) async {
    try {
      await _withStallWatchdog(t, gen);
      if (t.generation != gen) return; // abandoned; queue already moved on
      t.state = DlState.done;
      t.progress = 1;
      t.error = null;
    } catch (e) {
      if (t.generation != gen) return;
      t.generation++; // invalidate the zombie before retrying/failing
      if (t.attempts < maxAttempts) {
        t.state = DlState.queued;
        t.progress = 0;
        t.error = 'Retrying…';
        t.notBefore = DateTime.now().add(retryDelay(t.attempts));
        tasks.remove(t.item.id);
        tasks[t.item.id] = t; // back of the queue: others go first
        Timer(retryDelay(t.attempts), _pump);
      } else {
        t.state = DlState.failed;
        t.error = e is TimeoutException ? 'Download stalled — tap Download to retry' : '$e';
      }
    }
    notifyListeners();
    if (_web) {
      // Browsers throttle/block bursts of downloads; space them out.
      // The fetch itself already ran, so a hidden tab only delays the
      // next song's start, never loses it.
      await Future<void>.delayed(webSpacing);
    }
  }

  Future<void> _withStallWatchdog(DlTask t, int gen) async {
    var finished = false;
    Object? error;
    StackTrace? trace;
    final run = Future<void>.sync(() {
      final r = debugRunner;
      if (r != null) return r(t, (p) => _progress(t, gen, p));
      return _web ? _runWeb(t, gen) : _run(t, gen);
    }).then((_) {
      finished = true;
    }, onError: (Object e, StackTrace s) {
      finished = true;
      error = e;
      trace = s;
    });
    final limit = _web ? webStallTimeout : stallTimeout;
    final tick = limit ~/ 4 < const Duration(milliseconds: 50) ? const Duration(milliseconds: 50) : limit ~/ 4;
    while (!finished) {
      // Race the runner: completion must free the slot at once, not at
      // the next watchdog tick (that held slots up to 11 s per song).
      await Future.any([run, Future<void>.delayed(tick)]);
      if (finished) break;
      if (t.holdWatchdog) {
        t.lastActivity = DateTime.now();
        continue;
      }
      if (DateTime.now().difference(t.lastActivity) > limit) {
        // _attempt invalidates the zombie's generation in its catch.
        throw TimeoutException('Download stalled');
      }
    }
    await run;
    if (error != null) Error.throwWithStackTrace(error!, trace ?? StackTrace.current);
  }

  /// Web: one file at a time through the browser. A song with no direct
  /// link fails its own attempts, never the whole batch.
  Future<void> _runWeb(DlTask t, int gen) async {
    final url = await webUrlFor?.call(t.item, settings.downloadQuality).timeout(const Duration(seconds: 20));
    _checkAlive(t, gen);
    if (url == null) throw StateError('No download link for this song');
    _progress(t, gen, 0.1);
    final safe = '${t.item.artistLine} - ${t.item.title}'.replaceAll(RegExp(r'[\\/:*?"<>|\n\r]'), '_');
    if (!await triggerBrowserDownload(url, '$safe.m4a')) throw StateError('Browser refused the download');
    _checkAlive(t, gen);
  }

  /// Downloads every song of a Byte playlist and remembers it, so new songs
  /// download too when "Keep downloaded playlists updated" is on.
  Future<int> downloadPlaylist(String playlistId, List<Item> items) async {
    await library.setPlaylistDownloaded(playlistId, true);
    return enqueue(items);
  }

  /// New songs in downloaded playlists (after a sync or an edit).
  void refreshPlaylists() {
    if (_web || !settings.keepPlaylistsUpdated) return;
    final ids = library.downloadedPlaylists;
    if (ids.isEmpty) return;
    final todo = <Item>[];
    for (final p in library.playlists.where((p) => ids.contains(p.id))) {
      for (final it in p.items) {
        final t = tasks[it.id];
        if (t != null) continue; // queued, running, done, or failed (retry by hand)
        if (!library.isDownloaded(it.id)) todo.add(it);
      }
    }
    if (todo.isNotEmpty) enqueue(todo);
  }

  /// "Download on Wi-Fi only": hold here until the phone is on Wi-Fi.
  Future<void> Function() waitForWifi = _waitForWifi;

  static Future<void> _waitForWifi() async {
    final c = Connectivity();
    bool wifi(List<ConnectivityResult> r) => r.contains(ConnectivityResult.wifi) || r.contains(ConnectivityResult.ethernet);
    if (wifi(await c.checkConnectivity())) return;
    await c.onConnectivityChanged.firstWhere(wifi);
  }

  Future<void> _run(DlTask t, int gen) async {
    File? partial; // the half-written file: removed if the download fails
    try {
      if (settings.downloadWifiOnly) {
        t.error = 'Waiting for Wi-Fi';
        t.holdWatchdog = true;
        notifyListeners();
        try {
          await waitForWifi();
        } finally {
          t.holdWatchdog = false;
        }
        t.error = null;
        _checkAlive(t, gen);
      }
      // M4A on every platform so tags + artwork can be written into the file.
      // 2.0.28: a hung resolve held its queue slot forever (Download all
      // stopped at 1-2 songs); it now times out and the song retries.
      // Highest quality download: Opus 256 where the platform plays it;
      // only iPhone needs MP4/AAC.
      final s = await resolver
          .resolve(t.item.id, settings.downloadQuality, preferMp4: defaultTargetPlatform == TargetPlatform.iOS)
          .timeout(resolveTimeout);
      _checkAlive(t, gen);
      final dir = await folder();
      _checkAlive(t, gen);
      final safe = '${t.item.artistLine} - ${t.item.title}'.replaceAll(RegExp(r'[\\/:*?"<>|\n\r]'), '_');
      final name = safe.length > 90 ? safe.substring(0, 90) : safe;
      // "Export compatible downloads": plain "Artist - Title.m4a" names that look
      // right in other music apps (no video id in the name).
      var file = File(settings.compatibleDownloads ? '${dir.path}/$name.${s.extension}' : '${dir.path}/$name [${t.item.id}].${s.extension}');
      // (a name another running download is still writing counts as taken)
      for (var k = 2; settings.compatibleDownloads && (await file.exists() || await File('${file.path}.part').exists()) && k < 1000; k++) {
        file = File('${dir.path}/$name ($k).${s.extension}');
      }
      // Unique per attempt: an abandoned attempt's zombie fetch can never
      // clobber the retry's file.
      final tmp = File('${file.path}.$gen.part');
      partial = tmp;
      await fetchToFile(Uri.parse(s.url), tmp, s.contentLength, s.userAgent, (p) => _progress(t, gen, p),
          cancelled: () => t.generation != gen);
      _checkAlive(t, gen);
      await tmp.rename(file.path);
      String? coverPath;
      Uint8List? cover;
      final art = t.item.thumbAt(720);
      if (art != null) {
        try {
          final r = await net.get(Uri.parse(art), timeout: const Duration(seconds: 20));
          if (r.ok && r.body.isNotEmpty) {
            cover = r.body;
            final cf = File('${dir.path}/.covers/${t.item.id}.jpg');
            await cf.parent.create(recursive: true);
            await cf.writeAsBytes(cover);
            coverPath = cf.path;
          }
        } catch (_) {}
      }
      _checkAlive(t, gen);
      try {
        // Off the main isolate: rewriting the M4A synchronously blocked
        // the isolate that also serves the playing song's stream pieces.
        final path = file.path;
        final itemJson = t.item.toJson();
        await Isolate.run(() => writeTags(File(path), Item.fromJson(itemJson), cover));
      } catch (_) {
        /* the song still plays; the library keeps its details */
      }
      await library.putDownload(
        DownloadRecord(item: t.item, path: file.path, coverPath: coverPath, bytes: await file.length(), mime: s.mime, at: DateTime.now()),
      );
    } catch (e) {
      // a failed download used to leave its ".part" file behind for good
      try {
        if (partial != null && await partial.exists()) await partial.delete();
      } catch (_) {}
      rethrow; // the queue engine decides retry vs failed
    }
  }

  Future<void> delete(String id) async {
    final r = library.download(id);
    if (r != null) {
      for (final p in [r.path, r.coverPath]) {
        if (p == null) continue;
        try {
          final f = File(p);
          if (await f.exists()) await f.delete();
        } catch (_) {}
      }
    }
    tasks.remove(id)?.generation++; // cancel a running attempt
    await library.removeDownloadRecord(id);
    _persist();
    notifyListeners();
  }

  void retry(String id) {
    final t = tasks[id];
    if (t == null) return;
    t.state = DlState.queued;
    t.error = null;
    t.progress = 0;
    t.attempts = 0;
    t.notBefore = DateTime.now();
    notifyListeners();
    _persist();
    _pump();
  }

  int get totalBytes => library.downloads.fold(0, (a, r) => a + r.bytes);
}

/// Background-fetch rate cap in bytes/sec (0 = unlimited), consulted by
/// every [fetchToFile] call — downloads and Automix prefetch alike.
/// main.dart sets it while a streamed song plays so background fetches
/// never take the bandwidth the playing song needs (2.0.28 stutter).
int Function()? fetchToFileRateCap;

/// Downloads [url] into [out] in 4 MB ranges (YouTube serves big files that way).
Future<void> fetchToFile(Uri url, File out, int? total, String? ua, void Function(double) onProgress,
    {bool Function()? cancelled, int Function()? rateCap}) async {
  if (total != null && total <= 0) total = null; // unknown length, not zero
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
  final sink = out.openWrite();
  var got = 0;
  var windowStart = DateTime.now();
  var windowBytes = 0;
  try {
    const chunk = 4 * 1024 * 1024;
    while (true) {
      if (cancelled?.call() ?? false) throw const _Abandoned();
      final end = total == null ? null : (got + chunk - 1).clamp(0, total - 1);
      final req = await client.getUrl(url);
      if (ua != null) req.headers.set(HttpHeaders.userAgentHeader, ua);
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=$got-${end ?? ''}');
      final res = await req.close().timeout(const Duration(seconds: 30));
      if (res.statusCode != 200 && res.statusCode != 206) throw HttpException('download refused (${res.statusCode})');
      var chunkBytes = 0;
      await for (final b in res.timeout(const Duration(seconds: 30))) {
        if (cancelled?.call() ?? false) throw const _Abandoned();
        sink.add(b);
        got += b.length;
        chunkBytes += b.length;
        // Clamp: a wrong contentLength must not push progress past 1
        // (the progress ring asserts outside 0..1).
        // Always signal, even with unknown length: the queue's stall
        // watchdog reads this as "still alive".
        onProgress(total != null && total > 0 ? (got / total).clamp(0.0, 1.0) : 0);
        // Playback priority: pause reading (TCP backpressure throttles
        // the sender) once this second's background budget is spent.
        final cap = rateCap?.call() ?? fetchToFileRateCap?.call() ?? 0;
        if (cap > 0) {
          windowBytes += b.length;
          final elapsed = DateTime.now().difference(windowStart);
          if (elapsed >= const Duration(seconds: 1)) {
            windowStart = DateTime.now();
            windowBytes = 0;
          } else if (windowBytes >= cap) {
            // Proportional: one big chunk must not burst past the cap.
            var wait = Duration(milliseconds: windowBytes * 1000 ~/ cap) - elapsed;
            while (wait > Duration.zero) {
              if (cancelled?.call() ?? false) throw const _Abandoned();
              final slice = wait > const Duration(milliseconds: 200) ? const Duration(milliseconds: 200) : wait;
              await Future<void>.delayed(slice);
              wait -= slice;
            }
            windowStart = DateTime.now();
            windowBytes = 0;
          }
        }
      }
      // 2.0.4 QA: an empty 206 chunk with bytes still owed looped here
      // forever re-asking for the same range.
      if (chunkBytes == 0 && total != null && got < total) throw const HttpException('download stopped early');
      if (total == null || got >= total || res.statusCode == 200) break;
    }
  } finally {
    await sink.close();
    client.close(force: true);
  }
  if (total != null && got < total) throw const HttpException('download stopped early');
}
