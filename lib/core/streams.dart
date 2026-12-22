import 'dart:async';

import 'innertube.dart';
import 'innertube_parse.dart';

enum AudioQuality { low, normal, high }

class AudioStream {
  final int itag;
  final String url;
  final String mime; // e.g. audio/webm; codecs="opus"
  final int bitrate;
  final int? contentLength;
  final int? durationMs;
  final double? loudnessDb;
  final DateTime expiresAt;
  final String client;
  final String? userAgent;
  const AudioStream({
    required this.itag,
    required this.url,
    required this.mime,
    required this.bitrate,
    this.contentLength,
    this.durationMs,
    this.loudnessDb,
    required this.expiresAt,
    required this.client,
    this.userAgent,
  });
  bool get isOpus => mime.contains('opus');
  bool get isMp4 => mime.startsWith('audio/mp4');
  String get extension => isMp4 ? 'm4a' : 'webm';
  bool get expired => DateTime.now().isAfter(expiresAt.subtract(const Duration(minutes: 10)));
  @override
  String toString() => 'AudioStream(itag $itag, $mime, ${bitrate ~/ 1000} kbps, $client)';
}

/// Picks the audio stream for a quality. [preferMp4] is required on iOS/Safari
/// (no WebM/Opus there); Android plays both.
AudioStream? pickAudioStream(Map<String, dynamic> player, AudioQuality q, {bool preferMp4 = false}) {
  final fmts = (dig(player, ['streamingData', 'adaptiveFormats']) as List? ?? const [])
      .whereType<Map>()
      .where((f) => (f['mimeType'] as String? ?? '').startsWith('audio/') && f['url'] is String)
      .toList();
  if (fmts.isEmpty) return null;
  var pool = fmts;
  if (preferMp4) {
    final mp4 = fmts.where((f) => (f['mimeType'] as String).startsWith('audio/mp4')).toList();
    // 2.0.29: no MP4 on this client = no stream from this client.
    // Handing iOS an Opus link (old fallback) only gives a song that
    // sits at 0:00 forever; the next client may have a real MP4.
    if (mp4.isEmpty) return null;
    pool = mp4;
  }
  // drop DRC / dubbed duplicates when an original exists
  final originals = pool.where((f) => f['isDrc'] != true && !(f['audioTrack'] is Map && (f['audioTrack'] as Map)['audioIsDefault'] == false)).toList();
  if (originals.isNotEmpty) pool = originals;
  pool.sort((a, b) => (a['bitrate'] as num? ?? 0).compareTo(b['bitrate'] as num? ?? 0));
  final Map f = switch (q) {
    AudioQuality.low => pool.first,
    AudioQuality.high => bestAudioFormat(pool),
    AudioQuality.normal => pool.lastWhere((f) => (f['bitrate'] as num? ?? 0) <= 140000, orElse: () => pool.first),
  };
  final url = f['url'] as String;
  final exp = int.tryParse(Uri.parse(url).queryParameters['expire'] ?? '');
  final client = player['_client'] as String? ?? '';
  return AudioStream(
    itag: (f['itag'] as num).toInt(),
    url: url,
    mime: f['mimeType'] as String,
    bitrate: (f['bitrate'] as num? ?? 0).toInt(),
    contentLength: int.tryParse('${f['contentLength'] ?? ''}'),
    durationMs: int.tryParse('${f['approxDurationMs'] ?? ''}'),
    loudnessDb: (f['loudnessDb'] as num?)?.toDouble(),
    expiresAt: exp != null ? DateTime.fromMillisecondsSinceEpoch(exp * 1000) : DateTime.now().add(const Duration(hours: 5)),
    client: client,
    userAgent: switch (client) {
      'IOS' => iosClient.userAgent,
      'ANDROID_VR' => androidVr.userAgent,
      'ANDROID_MUSIC' => androidMusic.userAgent,
      'WEB_REMIX' => webRemix.userAgent,
      _ => visionOs.userAgent,
    },
  );
}

/// Best audio: the highest-quality audio-only stream the source offers
/// (2.0.28, Apu: sabse high quality). Ranked by bitrate with a small Opus
/// bonus (Opus sounds better than AAC at the same bitrate, so Opus 160
/// beats AAC 160, but a real 256/320 stream always wins over 160).
Map bestAudioFormat(List<Map> pool) {
  double score(Map f) {
    final b = (f['bitrate'] as num? ?? 0).toDouble();
    final opus = (f['mimeType'] as String? ?? '').contains('opus');
    return b * (opus ? 1.15 : 1.0);
  }

  Map best = pool.first;
  for (final f in pool) {
    if (score(f) > score(best)) best = f;
  }
  return best;
}

/// Under this a "Best" stream counts as a low fallback (worth one more try on the main client).
const lowBitrate = 100000;

class StreamResolver {
  final InnerTube yt;
  final Map<String, (AudioQuality, bool, AudioStream)> _cache = {};
  final Duration retryPause;

  /// One client that never answers must not hold the song hostage
  /// (2.0.29: pehla source hang = gaana 0:00 par atka). Tests shorten.
  Duration clientTimeout = const Duration(seconds: 6);

  /// Cap on the highest-quality sweep across clients. Whatever better
  /// stream arrived inside the cap is kept; the sweep never blocks
  /// play past it. Tests shorten.
  Duration sweepTimeout = const Duration(seconds: 4);

  /// Overall cap for one resolve (all clients/attempts/probes):
  /// gaana loading par 60s atka na rahe (2.0.30). Tests shorten.
  Duration resolveDeadline = const Duration(seconds: 18);
  StreamResolver(this.yt, {this.retryPause = const Duration(milliseconds: 300)});

  /// Resolves a playable audio stream. Each candidate client's stream is
  /// probed past its first megabyte (where YouTube cuts off streams that
  /// need tokens Byte can't make), so the player only ever gets one that
  /// will play to the end.
  ///
  /// [avoid] names clients whose stream just failed mid-song: they're tried last.
  Future<AudioStream> resolve(String videoId, AudioQuality q, {bool preferMp4 = false, bool probe = true, Set<String> avoid = const {}}) async {
    final c = _cache[videoId];
    // (an Opus stream cached for Android must not be handed to an iPhone player)
    // A cached low fallback (itag 139, 50 kbps) is never served again
    // for a Best request: re-resolve, another client may answer now.
    if (avoid.isEmpty &&
        c != null &&
        c.$1 == q &&
        (c.$2 == preferMp4 || c.$3.isMp4) &&
        !c.$3.expired &&
        !(q == AudioQuality.high && c.$3.bitrate < lowBitrate)) return c.$3;
    Object? lastError;
    final deadlineAt =
        DateTime.now().millisecondsSinceEpoch + resolveDeadline.inMilliseconds;
    Duration remaining() => Duration(
        milliseconds:
            deadlineAt - DateTime.now().millisecondsSinceEpoch);
    Duration capped(Duration d) {
      final r = remaining();
      return r < d ? (r.isNegative ? Duration.zero : r) : d;
    }

    final order = [...playerClients.where((c) => !avoid.contains(c.name)), ...playerClients.where((c) => avoid.contains(c.name))];
    for (final client in order) {
      if (remaining() <= Duration.zero) {
        throw TimeoutException('stream resolve deadline', resolveDeadline);
      }
      // A network hiccup on the good client must not push playback onto a
      // client whose streams stop after 1 MB: each client gets a second try.
      for (var attempt = 0; attempt < 2; attempt++) {
        try {
          final p = await yt.player(videoId, clients: [client]).timeout(capped(clientTimeout));
          final s = pickAudioStream(p, q, preferMp4: preferMp4);
          if (s == null) break;
          if (probe) {
            final whole = await _servesWholeFile(s, budget: remaining());
            if (whole == false) {
              lastError = StateError('stream from ${client.name} stops after the first part');
              break;
            }
            // whole == null ("couldn't tell", e.g. range requests
            // answered oddly through the web proxy) must not veto
            // the stream: retrying every client the same way ended
            // with no song at all (2.0.29). Only a proven cut-off
            // (false, above) rejects; load recovery covers the rest.
          }
          // 2.0.28 highest quality: the first client answering used to
          // win even at 128-160 kbps while another client had 256.
          // Below 200 kbps, quickly ask the other clients and keep the
          // best (deadline-capped so a slow network still starts fast
          // on the stream already in hand).
          if (q == AudioQuality.high && s.bitrate < 200000) {
            var best = s;
            // Ask the other clients in parallel, not one by one: most
            // songs top out at 160, so a sequential sweep would delay
            // every song start hunting for a 256 that may not exist.
            // 2.0.29: collect answers as they land and keep whatever
            // arrived by the deadline — the old Future.wait timeout
            // threw away a good itag 140 because one other client
            // hung, leaving iPhone with the 50 kbps itag 139. And a
            // probe that merely "couldn't tell" (null, e.g. the web
            // proxy answering range requests oddly) no longer vetoes
            // a clearly better stream; only a proven cut-off does.
            final others = order.where((c) => c != client && !avoid.contains(c.name)).toList();
            var pending = others.length;
            var sweepLive = true;
            final done = Completer<void>();
            for (final other in others) {
              () async {
                try {
                  // Late sweep answers must not keep eating bandwidth
                  // after the cap: their request timeout IS the cap.
                  final p2 = await yt
                      .player(videoId, clients: [other])
                      .timeout(capped(sweepTimeout));
                  if (!sweepLive) return;
                  final s2 = pickAudioStream(p2, q, preferMp4: preferMp4);
                  if (s2 != null &&
                      s2.bitrate > best.bitrate &&
                      (!probe ||
                          await _servesWholeFile(s2, budget: remaining()) !=
                              false) &&
                      sweepLive &&
                      s2.bitrate > best.bitrate) {
                    best = s2;
                  }
                } catch (_) {}
                if (--pending == 0 && !done.isCompleted) done.complete();
              }();
            }
            if (pending > 0) {
              await done.future.timeout(capped(sweepTimeout),
                  onTimeout: () {});
            }
            sweepLive = false;
            // The 50 kbps last resort is played, never cached: the
            // next tap/retry re-resolves instead of replaying it.
            if (best.bitrate >= lowBitrate) {
              _cache[videoId] = (q, preferMp4, best);
              if (_cache.length > 200) _cache.remove(_cache.keys.first);
            }
            return best;
          }
          _cache[videoId] = (q, preferMp4, s);
          if (_cache.length > 200) _cache.remove(_cache.keys.first);
          return s;
        } catch (e) {
          lastError = e;
          await Future<void>.delayed(capped(retryPause));
        }
      }
    }
    throw lastError ?? StateError('No audio stream for $videoId');
  }

  /// true = plays to the end, false = cut off partway, null = couldn't tell.
  /// Probes just past 1 MB (where token-less streams get cut), the middle
  /// and the tail — a tail-only probe passed streams that died mid-song.
  Future<bool?> _servesWholeFile(AudioStream s, {Duration? budget}) async {
    final len = s.contentLength;
    if (len == null) return true;
    // 2.0.29: small files used to skip the probe entirely — the dead
    // 1.2 MB itag 139 link passed unchecked and sat at 0:00. Probe
    // the tail at least; a refused tail means the link is dead.
    final spots = (len < 1500000
            ? <int>{len - 2048}
            : <int>{1 << 20, len ~/ 2, len - 2048})
        .where((o) => o > 0 && o < len - 1024)
        .toList()
      ..sort();
    if (spots.isEmpty) return true;
    final probeDeadline = budget == null
        ? null
        : DateTime.now().millisecondsSinceEpoch + budget.inMilliseconds;
    for (final start in spots) {
      var probeTimeout = const Duration(seconds: 5);
      if (probeDeadline != null) {
        final left = probeDeadline - DateTime.now().millisecondsSinceEpoch;
        if (left <= 0) return null;
        if (left < probeTimeout.inMilliseconds) {
          probeTimeout = Duration(milliseconds: left);
        }
      }
      try {
        final r = await yt.net.get(
          Uri.parse('${s.url}&range=$start-${start + 2047}'),
          headers: s.userAgent == null ? const {} : {'User-Agent': s.userAgent!},
          timeout: probeTimeout,
        );
        if (r.status == 403 || r.status == 404 || r.status == 410) return false;
        if (r.status != 200 && r.status != 206) return null;
      } catch (_) {
        return null;
      }
    }
    return true;
  }

  void forget(String videoId) => _cache.remove(videoId);

  /// The stream already resolved for [videoId], if any.
  AudioStream? cached(String videoId) => _cache[videoId]?.$3;
}
