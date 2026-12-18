import 'dart:async';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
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
  DlTask(this.item, {this.state = DlState.queued, this.progress = 0});
}

/// Saves songs for offline listening, with title/artist/album/cover written
/// into the file itself (M4A) and kept in the library.
class Downloads extends ChangeNotifier {
  final StreamResolver resolver;
  final Library library;
  final Settings settings;
  final Net net;
  final Map<String, DlTask> tasks = {};
  int _running = 0;
  static const maxParallel = 2;

  Downloads(this.resolver, this.library, this.settings, this.net);

  /// Android/iOS save into Byte's library; the web hands each file to the
  /// browser's own Downloads (2.0.1: Liked → Download all works on web too).
  bool get supported => true;

  /// Web only: direct audio link for a song (wired in main.dart to the
  /// same resolver web playback uses).
  static Future<Uri?> Function(Item it, AudioQuality q)? webUrlFor;
  bool _webRunning = false;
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
    if (kIsWeb) {
      unawaited(_pumpWeb());
    } else {
      _pump();
    }
    return queued;
  }

  /// Web download-all: one file at a time through the browser, skipping
  /// songs with no direct link instead of stopping the whole batch.
  Future<void> _pumpWeb() async {
    if (_webRunning) return;
    _webRunning = true;
    try {
      while (true) {
        final next = tasks.values.where((t) => t.state == DlState.queued).firstOrNull;
        if (next == null) return;
        next.state = DlState.running;
        next.error = null;
        notifyListeners();
        try {
          final url = await webUrlFor?.call(next.item, settings.downloadQuality).timeout(const Duration(seconds: 20));
          if (url == null) throw StateError('No download link for this song');
          final safe = '${next.item.artistLine} - ${next.item.title}'.replaceAll(RegExp(r'[\\/:*?"<>|\n\r]'), '_');
          if (!await triggerBrowserDownload(url, '$safe.m4a')) throw StateError('Browser refused the download');
          next.state = DlState.done;
          next.progress = 1;
        } catch (e) {
          next.state = DlState.failed;
          next.error = '$e';
        }
        notifyListeners();
        // Browsers throttle/block bursts of downloads; space them out.
        await Future<void>.delayed(const Duration(milliseconds: 900));
      }
    } finally {
      _webRunning = false;
    }
  }

  void _pump() {
    while (_running < maxParallel) {
      final next = tasks.values.where((t) => t.state == DlState.queued).firstOrNull;
      if (next == null) return;
      _running++;
      next.state = DlState.running;
      notifyListeners();
      _run(next).whenComplete(() {
        _running--;
        _pump();
      });
    }
  }

  /// Downloads every song of a Byte playlist and remembers it, so new songs
  /// download too when "Keep downloaded playlists updated" is on.
  Future<int> downloadPlaylist(String playlistId, List<Item> items) async {
    await library.setPlaylistDownloaded(playlistId, true);
    return enqueue(items);
  }

  /// New songs in downloaded playlists (after a sync or an edit).
  void refreshPlaylists() {
    if (kIsWeb || !settings.keepPlaylistsUpdated) return;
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

  Future<void> _run(DlTask t) async {
    File? partial; // the half-written file: removed if the download fails
    try {
      if (settings.downloadWifiOnly) {
        t.error = 'Waiting for Wi-Fi';
        notifyListeners();
        await waitForWifi();
        t.error = null;
      }
      // M4A on every platform so tags + artwork can be written into the file.
      final s = await resolver.resolve(t.item.id, settings.downloadQuality, preferMp4: true);
      final dir = await folder();
      final safe = '${t.item.artistLine} - ${t.item.title}'.replaceAll(RegExp(r'[\\/:*?"<>|\n\r]'), '_');
      final name = safe.length > 90 ? safe.substring(0, 90) : safe;
      // "Export compatible downloads": plain "Artist - Title.m4a" names that look
      // right in other music apps (no video id in the name).
      var file = File(settings.compatibleDownloads ? '${dir.path}/$name.${s.extension}' : '${dir.path}/$name [${t.item.id}].${s.extension}');
      // (a name another running download is still writing counts as taken)
      for (var k = 2; settings.compatibleDownloads && (await file.exists() || await File('${file.path}.part').exists()) && k < 1000; k++) {
        file = File('${dir.path}/$name ($k).${s.extension}');
      }
      final tmp = File('${file.path}.part');
      partial = tmp;
      await fetchToFile(Uri.parse(s.url), tmp, s.contentLength, s.userAgent, (p) {
        t.progress = p;
        notifyListeners();
      });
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
      try {
        writeTags(file, t.item, cover);
      } catch (_) {
        /* the song still plays; the library keeps its details */
      }
      await library.putDownload(
        DownloadRecord(item: t.item, path: file.path, coverPath: coverPath, bytes: await file.length(), mime: s.mime, at: DateTime.now()),
      );
      t.state = DlState.done;
      t.progress = 1;
    } catch (e) {
      t.state = DlState.failed;
      t.error = '$e';
      // a failed download used to leave its ".part" file behind for good
      try {
        if (partial != null && await partial.exists()) await partial.delete();
      } catch (_) {}
    }
    notifyListeners();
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
    tasks.remove(id);
    await library.removeDownloadRecord(id);
    notifyListeners();
  }

  void retry(String id) {
    final t = tasks[id];
    if (t == null) return;
    t.state = DlState.queued;
    t.error = null;
    t.progress = 0;
    notifyListeners();
    if (kIsWeb) {
      unawaited(_pumpWeb());
    } else {
      _pump();
    }
  }

  int get totalBytes => library.downloads.fold(0, (a, r) => a + r.bytes);
}

/// Downloads [url] into [out] in 4 MB ranges (YouTube serves big files that way).
Future<void> fetchToFile(Uri url, File out, int? total, String? ua, void Function(double) onProgress) async {
  if (total != null && total <= 0) total = null; // unknown length, not zero
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
  final sink = out.openWrite();
  var got = 0;
  try {
    const chunk = 4 * 1024 * 1024;
    while (true) {
      final end = total == null ? null : (got + chunk - 1).clamp(0, total - 1);
      final req = await client.getUrl(url);
      if (ua != null) req.headers.set(HttpHeaders.userAgentHeader, ua);
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=$got-${end ?? ''}');
      final res = await req.close().timeout(const Duration(seconds: 30));
      if (res.statusCode != 200 && res.statusCode != 206) throw HttpException('download refused (${res.statusCode})');
      var chunkBytes = 0;
      await for (final b in res.timeout(const Duration(seconds: 30))) {
        sink.add(b);
        got += b.length;
        chunkBytes += b.length;
        // Clamp: a wrong contentLength must not push progress past 1
        // (the progress ring asserts outside 0..1).
        if (total != null && total > 0) onProgress((got / total).clamp(0.0, 1.0));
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
