// Byte © 2026 Apurba Laskar
// Web: Byte's own Media Session bridge (the JS half lives in
// web/index.html as window.__byteMediaSession). audio_service_web also
// writes the session, but only the control that matches the moment
// (play XOR pause), with speed 0 while a song loads — on iPhone Safari
// that reads as "paused" and the lock-screen session dies, so the next
// song never starts in the background (Apu's video, 18 Dec). This bridge
// always registers play/pause/next/prev/seek, keeps metadata + position
// state fresh, and forwards lock-screen taps and visibility changes.
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

class MediaSessionBridge {
  MediaSessionBridge._();
  static void Function(String action, double? seekSeconds)? onAction;
  static bool _installed = false;

  static JSObject? get _js {
    try {
      return globalContext.getProperty<JSObject?>('__byteMediaSession'.toJS);
    } catch (_) {
      return null;
    }
  }

  static bool get hidden {
    try {
      final doc = globalContext.getProperty<JSObject?>('document'.toJS);
      return doc?.getProperty<JSBoolean?>('hidden'.toJS)?.toDart ?? false;
    } catch (_) {
      return false;
    }
  }

  static void install() {
    if (_installed) return;
    _installed = true;
    try {
      // JS lock-screen / visibility events land here.
      globalContext.setProperty(
        '__byteMediaAction'.toJS,
        ((JSString action, JSAny? seek) {
          final s = seek?.isA<JSNumber>() == true
              ? (seek as JSNumber).toDartDouble
              : null;
          onAction?.call(action.toDart, s);
        }).toJS,
      );
      _js?.callMethod<JSAny?>('install'.toJS);
    } catch (_) {}
  }

  /// Actions the JS bridge queued (lock-screen taps, visibility) that
  /// the Dart callback may have missed — e.g. the callback registration
  /// raced, or iOS delivered the tap while Dart was suspended. The
  /// handler drains this on every tick, so a lock-screen pause/play is
  /// never silently lost (Apu: lock screen se pause/play kaam nahi kar
  /// raha, app mein jaane par kaam kar raha hai).
  static List<({String action, double? seek})> drain() {
    try {
      final raw = _js?.callMethod<JSAny?>('drain'.toJS);
      if (raw == null || !raw.isA<JSArray>()) return const [];
      final list = (raw as JSArray).toDart;
      final out = <({String action, double? seek})>[];
      for (final e in list) {
        if (e == null || !e.isA<JSArray>()) continue;
        final pair = (e as JSArray).toDart;
        if (pair.isEmpty) continue;
        final name = pair[0];
        if (name == null || !name.isA<JSString>()) continue;
        double? seek;
        if (pair.length > 1) {
          final s = pair[1];
          if (s != null && s.isA<JSNumber>())
            seek = (s as JSNumber).toDartDouble;
        }
        out.add((action: (name as JSString).toDart, seek: seek));
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  /// Synchronous localStorage mirror of the resume point: Hive writes
  /// (IndexedDB) may not flush when iOS kills the tab/PWA, localStorage
  /// writes land before pagehide returns (Apu: web app close karte hi
  /// gaana band — reopen par wahi gaana/spot/queue wapas aana chahiye).
  static void saveResume(String json) {
    try {
      _js?.callMethod<JSAny?>('saveResume'.toJS, json.toJS);
    } catch (_) {}
  }

  static String? loadResume() {
    try {
      final v = _js?.callMethod<JSAny?>('loadResume'.toJS);
      return (v != null && v.isA<JSString>()) ? (v as JSString).toDart : null;
    } catch (_) {
      return null;
    }
  }

  /// Real <audio> element state [posMs, paused, readyState], or null
  /// when no element/bridge. just_audio_web emits no playback event on
  /// timeupdate, so event position is NOT proof of sound on web.
  static ({int posMs, bool paused, int readyState, String src})? audioState() {
    try {
      final raw = _js?.callMethod<JSAny?>('audioState'.toJS);
      if (raw == null || !raw.isA<JSArray>()) return null;
      final list = (raw as JSArray).toDart;
      if (list.length < 3) return null;
      double numAt(int i) => (list[i] != null && list[i]!.isA<JSNumber>())
          ? (list[i] as JSNumber).toDartDouble
          : 0;
      final srcRaw = list.length > 3 ? list[3] : null;
      return (
        posMs: (numAt(0) * 1000).round(),
        paused: numAt(1) != 0,
        readyState: numAt(2).round(),
        src: (srcRaw != null && srcRaw.isA<JSString>())
            ? (srcRaw as JSString).toDart
            : '',
      );
    } catch (_) {
      return null;
    }
  }

  /// Tell the JS bridge which stream URL the CURRENT song must be
  /// sounding from. The bridge then (a) reports that element's state,
  /// (b) only forwards 'ended' from that element, and (c) pauses any
  /// other element still sounding the previous song (Apu 19:15:
  /// Samjhawan UI/lyrics aa gaya, awaaz Binte Dil ki chal rahi thi).
  static void setExpectedSrc(String? url) {
    try {
      _js?.callMethod<JSAny?>('setExpectedSrc'.toJS, (url ?? '').toJS);
    } catch (_) {}
  }

  /// Synchronously pause EVERY audio element (JS el.pause()).
  /// Dart-side just_audio pause() is async and on iOS could land
  /// after the UI already switched — old song sounding under the
  /// new thumbnail/lyrics (Apu 2.0.23). This lands now.
  /// Synchronous iOS gesture unlock — call inside the tap, before
  /// any await (2.0.32).
  static void unlockAudio() {
    try {
      _js?.callMethod<JSAny?>('unlockAudio'.toJS);
    } catch (_) {}
  }

  static void silenceAll() {
    try {
      _js?.callMethod<JSAny?>('silenceAll'.toJS);
    } catch (_) {}
  }

  /// Mark the wedged element retired: the next <audio> just_audio
  /// creates reuses THIS element (iOS already unlocked it), so
  /// lock-screen advance after recovery keeps working (2.0.30).
  static void retireAudioElement() {
    try {
      _js?.callMethod<JSAny?>('retireAudioElement'.toJS);
    } catch (_) {}
  }

  /// iPhone/iPad Safari (iPad reports desktop macOS): MP4 needed.
  static bool get isAppleWeb {
    try {
      final nav = globalContext.getProperty<JSObject?>('navigator'.toJS);
      final ua = nav?.getProperty<JSString?>('userAgent'.toJS)?.toDart ?? '';
      final touch =
          nav?.getProperty<JSNumber?>('maxTouchPoints'.toJS)?.toDartDouble ??
              0;
      return ua.contains('iPhone') ||
          ua.contains('iPad') ||
          (ua.contains('Macintosh') && touch > 1);
    } catch (_) {
      return false;
    }
  }

  static void update({
    required String title,
    required String artist,
    required String album,
    String? artwork,
    required bool playing,
    required double positionSeconds,
    required double durationSeconds,
    required double rate,
  }) {
    try {
      install();
      _js?.callMethodVarArgs<JSAny?>('update'.toJS, [
        title.toJS,
        artist.toJS,
        album.toJS,
        (artwork ?? '').toJS,
        playing.toJS,
        positionSeconds.toJS,
        durationSeconds.toJS,
        rate.toJS,
      ]);
    } catch (_) {}
  }
}
